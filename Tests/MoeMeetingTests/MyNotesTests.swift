import Foundation
import Testing
@testable import MoeMeeting

@Suite struct TypedNotes {

    @Test func theyAreSavedReadAndRemovedWhenEmptied() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("moe-my-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(MyNotes.read(folder) == nil)
        MyNotes.save("pricing: 25 seats?\nask about legal", in: folder)
        #expect(MyNotes.read(folder) == "pricing: 25 seats?\nask about legal")
        let mode = try FileManager.default.attributesOfItem(atPath: MyNotes.url(folder).path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        MyNotes.save("  \n", in: folder)
        #expect(!FileManager.default.fileExists(atPath: MyNotes.url(folder).path))
    }

    @Test func theyReachTheNotesRequestFencedAndCapped() {
        #expect(MyNotes.promptNote(nil) == "" && MyNotes.promptNote("  ") == "")
        let note = MyNotes.promptNote("pricing: 25 seats?")
        #expect(note.contains("<<<\npricing: 25 seats?\n>>>"))
        #expect(note.contains("follow the transcript"))
        #expect(MyNotes.promptNote(String(repeating: "a", count: 9_000)).contains("[…]"))
        var context = MeetingSummaryPrompt.Context()
        context.ownNotes = "pricing: 25 seats?"
        let user = MeetingSummaryPrompt.user(transcript: "[00:01] you: hello", date: Date(timeIntervalSince1970: 0),
                                             duration: 60, bookmarks: [], captures: [], context: context)
        #expect(user.contains("pricing: 25 seats?"))
    }
}
