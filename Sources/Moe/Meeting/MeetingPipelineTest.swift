import Foundation
import MoeMeeting

/// `Moe --meeting-test`: the transcribe → diarize → format → summarise
/// pipeline over files, for scripts/test-meeting.sh. Uses the same
/// `SpeechModels` the app uses, so what passes here is what a meeting runs.
enum MeetingPipelineTest {
    static func run(source: URL, out: URL) async -> Int32 {
        @Sendable func err(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
        let system = source.appendingPathComponent("system.wav")
        let mic = source.appendingPathComponent("mic.wav")
        guard FileManager.default.fileExists(atPath: system.path), FileManager.default.fileExists(atPath: mic.path) else {
            err("meeting-test: need system.wav and mic.wav in \(source.path)"); return 2
        }
        do {
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { err("meeting-test: \(error)"); return 2 }
        try? FileManager.default.removeItem(at: out.appendingPathComponent("transcript.txt"))

        let config = Config.load()
        let router = SpeechRouter.forUser()
        let t0 = Date()
        do { try await router.parakeet.warmUp(progress: { err("  \($0)") }) } catch {
            err("meeting-test: speech model failed to load: \(error)"); return 3
        }
        err(String(format: "meeting-test: speech model ready in %.1f s", Date().timeIntervalSince(t0)))
        // `MOE_MEETING_TERMS=Name,Other Name` (debug builds): an invite's
        // names, as a live meeting has them once the calendar is read.
        func list(_ name: String) -> [String] {
            (TestHooks.env(name) ?? "").split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        }
        var invite = list("MOE_MEETING_TERMS")
        // `MOE_MEETING_RECORD=<meeting.json>` (debug builds): the list a live
        // meeting builds from that record's invite and title, with
        // `MOE_MEETING_KNOWN=A,B` as the remembered voices and
        // `MOE_MEETING_OWNER` as the owner's name — for replaying a meeting's
        // audio through today's vocabulary (docs/MEETING-ACCURACY.md).
        var recordAttendees: [MeetingAttendee] = []
        if let path = TestHooks.env("MOE_MEETING_RECORD") {
            let record = try? MeetingRecord.load(URL(fileURLWithPath: path))
            recordAttendees = record?.attendees ?? []
            let built = MeetingVocabulary.terms(attendees: record?.attendees ?? [], eventTitle: record?.eventTitle,
                                                known: list("MOE_MEETING_KNOWN"),
                                                owner: TestHooks.env("MOE_MEETING_OWNER"))
            invite = built + invite
            err("meeting-test: \(built.count) meeting term(s) from the record")
        }
        if TestHooks.env("MOE_ECHO_RUNS") == "off" { Timeline.cutsEchoedRuns = false }
        // `MOE_COPY_RULE=off` measures the loudspeaker copy rule against its
        // absence; `MOE_LOUDSPEAKERS=1` replays the audio as a call read as
        // on loudspeakers from the first second — on a clean microphone
        // track that is the rule's false-positive test.
        if TestHooks.env("MOE_COPY_RULE") == "off" { Timeline.usesCopyRule = false }
        let loudspeakers = TestHooks.env("MOE_LOUDSPEAKERS") == "1"
        let asr = SpeechModels(router: router, locale: config.locale,
                               meetingTerms: invite.isEmpty ? nil : MeetingTerms(invite))
        // The after-call pass, piece by piece, so each can be measured
        // against its absence (debug builds): `MOE_AFTERCALL_TEXT=off` keeps
        // the live words, `MOE_AFTERCALL_DIARIZER=online` the online
        // grouping, `MOE_LIGHTS_REFINE=off` the lights' whole-voice naming.
        // A `speaker-lights.ndjson` put in the out folder beforehand is read
        // as the meeting's own.
        let diarizer: MeetingDiarizer = TestHooks.env("MOE_AFTERCALL_DIARIZER") == "online"
            ? FluidDiarizer() : AfterCallDiarizer.standard()
        let transcriber = MeetingTranscriber(folder: out, asr: asr, diarizer: diarizer)
        if loudspeakers { transcriber.exposedRanges = { [0...Double.greatestFiniteMagnitude] } }
        transcriber.ownerVoice = MeetingOwnerVoiceprint()
        transcriber.afterCallText = TestHooks.env("MOE_AFTERCALL_TEXT") != "off"
        // `MOE_MEETING_STAGES=1`: the lines after each step of the finish,
        // as `stage-<step>.txt` in the out folder.
        if TestHooks.env("MOE_MEETING_STAGES") == "1" {
            let traceURL = out.appendingPathComponent("echo-trace.txt")
            FileManager.default.createFile(atPath: traceURL.path, contents: nil)
            let trace = try? FileHandle(forWritingTo: traceURL)
            Timeline.echoTrace = { seg, rule in
                trace?.write(Data("\(rule)\t\(String(format: "%.2f-%.2f", seg.start, seg.end))\t\(seg.text)\n".utf8))
            }
            transcriber.stageDump = { name, segments in
                if let data = try? JSONEncoder().encode(segments) {
                    try? data.write(to: out.appendingPathComponent("stage-\(name).json"))
                }
                try? (Timeline.format(segments) + "\n").write(to: out.appendingPathComponent("stage-\(name).txt"),
                                                              atomically: true, encoding: .utf8)
            }
        }
        if TestHooks.env("MOE_LIGHTS_REFINE") == "off" { SpeakerLightRefine.enabled = false }
        if TestHooks.env("MOE_LATE_JOINERS") == "off" { LateJoiners.enabled = false }
        transcriber.speakerLimit = OfflineDiarization.speakerLimit(
            roster: OfflineDiarization.rosterCount(SpeakerLightLog.load(folder: out)),
            invited: recordAttendees.count)

        // Frame counts from the files, as the recorder would report them.
        func frames(_ url: URL) -> Int {
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            return max(0, (size - Wav.headerBytes) / 2)
        }
        let available: (MeetingRecorder.Stream) -> Int = { $0 == .system ? frames(system) : frames(mic) }
        let urls: (MeetingRecorder.Stream) -> URL = { $0 == .system ? system : mic }
        let duration = Double(max(frames(system), frames(mic))) / meetingSampleRate

        let t1 = Date()
        // Live windows first (any full 30 s ones), then the remainder + diarization.
        while await transcriber.tick(available: available, url: urls) {}
        let segments = await transcriber.finish(available: available, url: urls)
        err(String(format: "meeting-test: transcribed + diarized %.1f s of audio in %.2f s; %d lines, speakers %@",
                   duration, Date().timeIntervalSince(t1), segments.count,
                   Timeline.speakerNumbers(segments).map(String.init).joined(separator: ",")))
        for w in transcriber.warnings { err("meeting-test: warning: \(w)") }
        for line in transcriber.afterCallLines { err("meeting-test: \(line)") }
        if let n = transcriber.speakerLimit { err("meeting-test: at most \(n) voices asked for") }
        if let line = transcriber.roomLine { err("meeting-test: \(line)") }

        let drift = DriftReport(systemFrames: frames(system), micFrames: frames(mic), wallSeconds: duration)
        // `MOE_MEETING_BOOKMARKS=3.5,7` (debug builds) plays "note this" at
        // those seconds, so the script can check the labels and the prompt.
        let bookmarks = (TestHooks.env("MOE_MEETING_BOOKMARKS") ?? "")
            .split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            .map { Bookmark(time: $0) }
        for b in bookmarks { Log.write("meeting: bookmark at \(Timeline.clock(b.time))") }
        // Two brains, on two sessions, exactly as a real meeting has them.
        // One brain for both was the bug: the scan's "reply with
        // {actions:…}" is what the notes request then got answered with.
        // If this file shared one, the script would pass over the failure
        // it exists to catch.
        let meetingID = UUID().uuidString.lowercased()
        let scanBrain: MeetingBrain? = config.meetingSummarise
            ? HermesMeetingBrain(config: config, purpose: .scan, meetingID: meetingID) : nil
        let brain: MeetingBrain? = config.meetingSummarise
            ? HermesMeetingBrain(config: config, purpose: .notes, meetingID: meetingID) : nil

        // The minute scan, run once over the whole transcript here — live it
        // fires every ActionItemScan.interval with whatever is new since the
        // last one (Conductor.scanForActionItems). Same prompt, same cursor,
        // same merge, so what the script checks is what a meeting does; the
        // fake gateway tells the scan from the summary by <new-lines>.
        var liveActions: [MeetingNotes.ActionItem] = []
        if let brain = scanBrain {
            var cursor = LiveCursor()
            let fresh = cursor.take(segments)
            if !fresh.isEmpty,
               let reply = try? await brain.complete(system: ActionItemScan.system,
                                                     user: ActionItemScan.user(newLines: Timeline.format(fresh))) {
                liveActions = ActionItemScan.merge(liveActions, ActionItemScan.parse(reply))
                err("meeting-test: minute scan found \(liveActions.count) action item(s)")
            }
        }

        // `MOE_MEETING_CAPTURES=1` (debug builds) stands in for two captures
        // taken during the meeting — a captioned screenshot and a clip — the
        // way `Conductor` hands them to `MeetingSession.finish`.
        var captures: [CaptureRecord] = []
        if TestHooks.env("MOE_MEETING_CAPTURES") == "1" {
            captures = [
                CaptureRecord(file: "shots/001-00m03s-screen-share.jpg", kind: .screenshot, at: 3.2, trigger: .auto,
                              reason: "screen-share", caption: "A slide titled Ship plan with Tuesday circled"),
                CaptureRecord(file: "clips/001-00m05s.mp4", kind: .recording, at: 5, trigger: .user, reason: "",
                              durationSeconds: 2.5),
            ]
            for c in captures {
                _ = try? MeetingScreenshot.write(Data("stand-in".utf8), to: out, relative: c.file)
            }
        }

        let outcome = await MeetingSummary.write(
            folder: out, segments: segments, startedAt: Date(), duration: duration, drift: drift,
            warnings: transcriber.warnings, bookmarks: bookmarks, liveActions: liveActions,
            room: transcriber.room,
            voiceprints: transcriber.voiceprints, voiceBook: MeetingSession.voiceBookFile,
            captures: captures, callApp: captures.isEmpty ? nil : "Zoom", brain: brain,
            summarise: config.meetingSummarise, deleteRecordings: false)
        err("meeting-test: \(outcome.message)")
        if let line = outcome.record.voiceLine { err("meeting-test: \(line)") }
        if let line = outcome.record.lightsLine { err("meeting-test: \(line)") }
        if let n = transcriber.diarizedSpeakers { err("meeting-test: diarizer found \(n) speaker(s)") }
        Log.write("meeting: \(outcome.message) (\(segments.count) lines, speakers \(outcome.record.speakers))")
        if let f = outcome.record.summaryFailure { err("meeting-test: no notes: \(f)") }
        print(Timeline.format(segments))
        return 0
    }

    /// `Moe --notes-contract <meetings folder>`: the notes contract run over
    /// every saved meeting's notes, as counts — how many pieces named a voice
    /// by its number before and after, and the owners' confidence. Reads
    /// each `meeting.json` and its transcript; writes nothing.
    @MainActor static func notesContract(_ folder: URL) -> Int32 {
        let dirs = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        var meetings = 0, withNumbers = 0, before = 0, after = 0
        var owners: [String: Int] = [:]
        var shownBefore = 0
        for dir in dirs.sorted(by: { $0.path < $1.path }) {
            guard let record = try? MeetingRecord.load(dir.appendingPathComponent("meeting.json")),
                  let notes = record.notes else { continue }
            meetings += 1
            let was = NotesContract.violations(notes).count
                + notes.actionItems.filter { NotesContract.mentionsAVoiceNumber($0.who) }.count
            shownBefore += notes.actionItems.filter { NotesContract.voice(in: $0.who) != nil }.count
            let transcript = (try? String(contentsOf: dir.appendingPathComponent(record.transcriptFile), encoding: .utf8)) ?? ""
            let invited = SpeakerNaming.nameable(attendees: record.attendees, youName: MeetingSession.ownerName())
            let kept = NotesContract.enforce(notes, names: record.nameBook, transcript: transcript,
                                             invited: invited, youName: MeetingSession.ownerName())
            let now = NotesContract.violations(kept).count
                + NotesContract.violations(MeetingNotes(title: "", summary: kept.markdown(date: record.startedAt, duration: record.durationSeconds))).count
            if was > 0 { withNumbers += 1 }
            before += was; after += now
            for item in kept.actionItems { owners[item.ownerConfidence?.rawValue ?? "none", default: 0] += 1 }
        }
        print("meetings with notes \(meetings); with a voice number \(withNumbers)")
        print("pieces naming a voice by number: before \(before), after \(after)")
        print("action items owned by a numbered voice before: \(shownBefore)")
        print("owners after: " + owners.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
        return 0
    }

    /// `Moe --voice-audit <people-voices.json>`: what the audit would set
    /// aside and hold out in a voice book, as counts — no names. Reads the
    /// file and writes nothing.
    static func voiceAudit(_ url: URL) -> Int32 {
        let book = VoiceBook.load(url)
        let findings = book.audited().findings
        let withSamples = findings.filter { $0.samples > 0 }
        let moved = findings.map(\.quarantined).reduce(0, +)
        let polluted = findings.filter { $0.quarantined > 0 || $0.held }.count
        print("entries \(book.people.count); with samples \(withSamples.count); samples \(findings.map(\.samples).reduce(0, +))")
        print("set aside \(moved) sample(s) in \(findings.filter { $0.quarantined > 0 }.count) entr(ies); "
              + "held out \(findings.filter(\.held).count); polluted \(polluted)")
        for f in findings.sorted(by: { $0.samples > $1.samples }) {
            print(String(format: "  entry: %d samples, %d set aside, least alike %@%@", f.samples, f.quarantined,
                         f.leastAlike.map { String(format: "%.2f", $0) } ?? "-", f.held ? ", held out" : ""))
        }
        return 0
    }

    /// `Moe --echo-rerun <meeting folder> <out folder>` (debug builds): a
    /// saved meeting's transcript put through the echo rules again as a
    /// call on loudspeakers throughout, names kept, written to
    /// `<out>/transcript.txt` for the scorer. Measures the copy rule on
    /// meetings whose audio is gone; `MOE_COPY_RULE=off` is the same
    /// without it. The saved lines are paragraphs, longer than the lines
    /// the rule meets in a meeting, so this undercounts what it removes.
    static func echoRerun(folder: URL, out: URL) -> Int32 {
        @Sendable func err(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
        if TestHooks.env("MOE_COPY_RULE") == "off" { Timeline.usesCopyRule = false }
        let record = try? MeetingRecord.load(folder.appendingPathComponent("meeting.json"))
        let names = record?.nameBook ?? SpeakerNameBook()
        guard let text = try? String(contentsOf: folder.appendingPathComponent("transcript.txt"), encoding: .utf8)
        else { err("echo-rerun: no transcript.txt in \(folder.path)"); return 2 }
        // A replay's own lines (`MOE_MEETING_STAGES=1`), line by line and
        // to the hundredth of a second, when the folder has them: the echo
        // rules meet them exactly as the finish did.
        var segments = Timeline.parse(text, names: names)
        let staged = folder.appendingPathComponent("stage-3-diarized.json")
        if let data = try? Data(contentsOf: staged), let lines = try? JSONDecoder().decode([Segment].self, from: data) {
            segments = lines
        }
        if TestHooks.env("MOE_ECHO_TRACE") == "1" {
            Timeline.echoTrace = { seg, rule in
                err("echo-trace\t\(rule)\t\(String(format: "%.2f-%.2f", seg.start, seg.end))\t\(seg.text)")
            }
        }
        let kept = Timeline.withoutEcho(segments, isolated: [], exposed: [0...Double.greatestFiniteMagnitude])
        let words = { (s: [Segment]) in s.filter(\.speaker.isYou).reduce(0) { $0 + Timeline.normalisedWords($1.text).count } }
        do {
            try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let url = out.appendingPathComponent("transcript.txt")
            try (Timeline.format(kept, names: names) + "\n").write(to: url, atomically: true, encoding: .utf8)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch { err("echo-rerun: \(error)"); return 2 }
        err("echo-rerun: \(segments.count) lines -> \(kept.count); `you` words \(words(segments)) -> \(words(kept))")
        return 0
    }
}
