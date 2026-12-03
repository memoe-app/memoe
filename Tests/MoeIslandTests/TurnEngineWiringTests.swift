import Foundation
import Testing
@testable import MoeIsland

/// The per-turn engine line and the island's hearing note, as the app
/// sources wire them. The policies are tested for real in
/// `MoeVoiceTests/TurnEngineTests`; these hold the wiring, read as text like
/// `CloudEngineTests`, because a policy nobody calls reports green forever.
struct TurnEngineWiringTests {

    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func read(_ path: String) throws -> String {
        try #require(try? String(contentsOf: Self.root.appendingPathComponent(path), encoding: .utf8),
                     "cannot read \(path)")
    }

    @Test func theNoteIsADimSystemRowAndNothingWhenEmpty() {
        #expect(IslandChat.hearingNoteRow("") == nil)
        #expect(IslandChat.hearingNoteRow("Getting the accurate model ready…")
                == .system(id: "hearing-note", text: "Getting the accurate model ready…"))
    }

    /// The island draws it, and only from the conductor's published note.
    @Test func theIslandDrawsTheNote() throws {
        let island = try read("Sources/Moe/IslandView.swift")
        #expect(island.contains("IslandChat.hearingNoteRow(c.hearingNote)"))
        let conductor = try read("Sources/Moe/Conductor.swift")
        #expect(conductor.contains("voice.hearingNote(listening: mode == .listening)"))
        #expect(conductor.contains("voice.onHearingChanged"))
    }

    /// Every turn's read ends in the engine line, on both branches.
    @Test func everyTurnLogsItsEngine() throws {
        let voice = try read("Sources/Moe/Voice/VoiceEngine.swift")
        #expect(voice.contains("TurnEngine.mayReadAccurately(accurateReady:"),
                "the turn is gated on accurateReady alone again — a paid Mac's first turns skip the cloud")
        #expect(voice.components(separatedBy: "TurnEngine.logLine(").count - 1 >= 2,
                "one of the two branches no longer names its engine")
        #expect(voice.contains("TurnEngine.logLine(.endpointerFallback"))
    }

    /// No live words while the accurate model loads: the turn is read, not
    /// dropped. And a read that threw is no answer, so it cannot erase them.
    @Test func anEmptyEndpointerOrAFailedReadDoesNotDropTheTurn() throws {
        let voice = try read("Sources/Moe/Voice/VoiceEngine.swift")
        #expect(voice.contains("TurnEngine.shouldWaitForAccurate(live: fallback"))
        #expect(voice.contains("if mayRead || waits {"), "the wait is decided and not used")
        #expect(voice.contains("return Heard(failed: true)"), "a read that threw counts as an empty answer again")
        #expect(voice.contains("var neverAnswered: Bool { timedOut || failed }"))
        #expect(voice.contains("let outcome: ReadOutcome = scored.neverAnswered ? .neverAnswered"))
    }

    /// The router reports the engine whose words they are: a cloud read that
    /// fell back is the local engine's.
    @Test func theRouterSaysWhoReadIt() throws {
        let router = try read("Sources/Moe/Speech/SttBackend.swift")
        #expect(router.contains("return (heard.text, heard.confidence, .cloud)"))
        #expect(router.contains("SpeechLanguages.usesWhisper(locale) ? .universal : .accurate"))
    }
}
