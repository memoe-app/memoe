import Foundation
import MoeMeeting
import Testing
@testable import Moe

/// "When it's writing the notes, I can't talk to Moe in the middle of it"
/// (the owner, 2026-12-17). Driven through the real Conductor: a meeting is
/// posed as recording, Stop is pressed, and the notes job is held open by a
/// stand-in that only finishes when the test says so. Everything asserted
/// is read while the notes are still being written.
///
/// Nothing here opens a device: the session is never started, the voice's
/// microphone request is answered by the test, and the notes never reach a
/// brain.
@MainActor
@Suite(.serialized)
struct MeetingVoiceBackTests {

    struct SilentAsr: MeetingAsr {
        func transcribeTimed(_ samples16k: [Float]) async throws -> [TimedToken] { [] }
    }

    /// The notes job, held open until `release`.
    @MainActor
    final class NotesGate {
        private(set) var entered = false
        private(set) var finished = false
        private var waiter: CheckedContinuation<Void, Never>?
        func hold() async {
            entered = true
            await withCheckedContinuation { waiter = $0 }
            finished = true
        }
        func release() { waiter?.resume(); waiter = nil }
    }

    private static func until(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() { try await Task.sleep(nanoseconds: 10_000_000) }
        try #require(condition(), "timed out waiting for \(what)")
    }

    private static func make() throws -> (Conductor, FakeBrain, MeetingSession, NotesGate) {
        try StallGuardConductorTests.requireScratchHome()
        var config = Config()
        config.replyChime = false
        config.screenContext = false
        config.wakeWordEnabled = true        // "Hey Moe" is on: it has to come back
        let brain = FakeBrain()
        let moe = Conductor(config: config, brain: brain)
        moe.voice.wakeMicrophoneCheck = { false }   // never the permission prompt
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("moe-meeting-voice-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let session = try MeetingSession(base: base, asr: SilentAsr(), diarizer: nil)
        moe.poseRecordingMeetingForTest(session)
        let gate = NotesGate()
        moe.meetingNotesForTest = { s in
            await gate.hold()
            return s.transcriptOnlyOutcome(reason: "test")
        }
        return (moe, brain, session, gate)
    }

    /// The posed meeting is wired as a real one: the voice is down and fed
    /// from the meeting's microphone. Without this the assertions below
    /// could pass on a voice that was never taken away.
    @Test func whileRecordingTheMeetingHasTheMicrophone() throws {
        let (moe, _, session, _) = try Self.make()
        #expect(moe.meeting.isRecording)
        #expect(moe.voice.externalInput)
        #expect(!moe.voice.wakeWordWanted)
        #expect(moe.meetingOwnsMicForTest)
        #expect(!session.recordingStopped)
    }

    @Test func stopGivesTheMicrophoneAndHeyMoeBackBeforeTheNotesAreWritten() async throws {
        let (moe, _, session, gate) = try Self.make()
        moe.stopMeeting()
        try await Self.until("the notes job to start") { gate.entered }

        // The notes are being written…
        #expect(moe.meeting == .stopping)
        #expect(!gate.finished)
        #expect(moe.meetingMenuTitle == "Writing your notes…")
        // …and the recording is over, the device is the voice's again, and
        // "Hey Moe" is asked for — not after the notes, now.
        #expect(session.recordingStopped, "the recorder still runs while the notes are written")
        #expect(!moe.voice.externalInput, "the voice is still fed from the meeting's microphone")
        #expect(moe.voice.wakeWordWanted, "\"Hey Moe\" is still off while the notes are written")
        // The talk key, the hotkey and dictation take their ordinary paths.
        #expect(!moe.meetingOwnsMicForTest)

        gate.release()
        try await Self.until("the notes to be done") {
            if case .done = moe.meeting { return true } else { return false }
        }
        #expect(moe.voice.wakeWordWanted)
        #expect(!moe.voice.externalInput)
    }

    /// A conversation with Moe while the notes are written neither waits
    /// for them nor ends them.
    @Test func aTurnWhileTheNotesAreWrittenLeavesTheNotesAlone() async throws {
        let (moe, brain, _, gate) = try Self.make()
        moe.stopMeeting()
        try await Self.until("the notes job to start") { gate.entered }

        moe.submit("what's on my calendar tomorrow?", origin: .typed, starter: .person)
        try await brain.waitForSends(1)
        brain.reply("Two things: the dentist at 9 and lunch with Dan.", end: .answered)
        #expect(moe.turns.contains { $0.role == .moe && $0.text.contains("dentist") })

        // The answer came and went; the notes are still being written.
        #expect(moe.meeting == .stopping)
        #expect(!gate.finished)

        gate.release()
        try await Self.until("the notes to be done") {
            if case .done = moe.meeting { return true } else { return false }
        }
        #expect(moe.turns.contains { $0.role == .moe && $0.text.contains("dentist") },
                "the notes finishing took the answer away")
    }
}
