import Foundation
import Testing
@testable import Moe

/// `NextCall`: a call that starts while the last meeting's notes are written.
struct NextCallTests {
    static let done = Conductor.MeetingState.done(url: URL(fileURLWithPath: "/tmp/notes.md"))

    @Test func theNextCallMayStartOnceTheLastMeetingHasLetGo() {
        // The 2026-12-08 Telegram call: the Chrome meeting was writing its
        // notes, its capture already closed.
        #expect(NextCall.mayStart(.stopping, captureFree: true))
        // Before the microphone is let go, nothing can record over it.
        #expect(!NextCall.mayStart(.stopping, captureFree: false))
    }

    @Test func nothingStartsOverAMeetingThatIsOn() {
        #expect(!NextCall.mayStart(.recording(since: Date()), captureFree: true))
        #expect(!NextCall.mayStart(.starting, captureFree: true))
        #expect(NextCall.mayStart(.off, captureFree: false))
        #expect(NextCall.mayStart(Self.done, captureFree: false))
    }

    @Test func notesStillBeingWrittenBehindKeepQuitAsking() {
        #expect(NextCall.quitState(Self.done, notesBehind: 1) == .stopping)
        #expect(NextCall.quitState(.off, notesBehind: 2) == .stopping)
        #expect(QuitDuringMeeting.decide(meeting: NextCall.quitState(Self.done, notesBehind: 1)) == .ask(.writingNotes))
        // The newer meeting still recording is the bigger thing to ask about.
        let on = Conductor.MeetingState.recording(since: Date())
        #expect(NextCall.quitState(on, notesBehind: 1) == on)
        // Nothing behind: exactly as before.
        #expect(NextCall.quitState(Self.done, notesBehind: 0) == Self.done)
    }
}
