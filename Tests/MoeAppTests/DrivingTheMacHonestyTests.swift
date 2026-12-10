import Testing
@testable import Moe

/// The owner's PDF, 2026-12-08, items 5 and 6: screen control could not
/// start and the brain called it "a backend configuration/provider
/// problem"; it changed the hide-desktop-icons setting and reported it as
/// done without seeing the screen; and it filled a fresh copy of a form
/// instead of the one the person had open.
struct DrivingTheMacHonestyTests {
    /// One space for every run of whitespace, so a re-wrap is not a failure.
    let text = FirstRun.drivingTheMac.split(whereSeparator: \.isWhitespace).joined(separator: " ")

    @Test func aScreenThatCannotStartIsSaidPlainlyWithItsFix() {
        #expect(text.contains("When `computer_use` cannot start, you cannot see or touch the screen."))
        #expect(text.contains("run `hermes computer-use doctor` yourself"))
        #expect(text.contains("Permissions › Moe's screen helper"))
        #expect(text.contains("Never call it a backend, configuration or provider problem"))
    }

    @Test func aChangeOnScreenIsDoneOnlyWhenSeen() {
        #expect(text.contains("Never report a change on the screen that you did not see."))
        #expect(text.contains("you could not look to check it took, never that it is done"))
    }

    @Test func theFormOnScreenIsTheOneTheyMean() {
        #expect(text.contains("The form on their screen is the one they mean."))
        #expect(text.contains("drag that tab into the purple Moe group"))
        #expect(text.contains("Never open a copy of their page and fill that instead."))
    }

    /// Existing installs pick the text up only on a version bump.
    @Test func theSectionVersionMoved() {
        #expect(FirstRun.drivingTheMacVersion >= 8)
    }
}
