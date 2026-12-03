import Foundation
import Testing
@testable import MoeBrain

/// A claim that work goes on after the turn, read against what the turn ran.
struct HandoffClaimTests {

    /// The wording BrainPrompt asks for after a hand-off, which StallGuard's
    /// closing-promise phrases never matched.
    static let promptShaped = "On it — that's running in the background now, and I'll let you know when it's done."

    @Test func stallGuardMissesThePromptsOwnWording() {
        #expect(StallGuard.promise(in: Self.promptShaped) == nil)
    }

    @Test func theClaimIsRecognised() {
        #expect(HandoffClaim.claim(in: Self.promptShaped) != nil)
        for s in ["I've kicked it off. I'll report back with the numbers.",
                  "Started a helper on it in the background.",
                  "I'll get back to you once the export finishes.",
                  "It's running now; you'll hear from me when it's ready."] {
            #expect(HandoffClaim.claim(in: s) != nil, "\(s)")
        }
    }

    @Test func offersQuestionsAndRefusalsAreNotClaims() {
        for s in ["Want me to run it in the background?",
                  "If you like, I'll let you know when it changes.",
                  "I can run that in the background if you want.",
                  "I can't run things in the background from here, so here it is: 42.",
                  "Your flight is at 10:05.",
                  "Let me know if you need anything else."] {
            #expect(HandoffClaim.claim(in: s) == nil, "\(s)")
        }
    }

    /// Structure decides: the same words are fine when a helper was started.
    @Test func aStartedHelperBacksTheClaim() {
        #expect(HandoffClaim.unbacked(reply: Self.promptShaped, tools: ["delegate_task"]) == nil)
        #expect(HandoffClaim.unbacked(reply: Self.promptShaped, tools: ["cronjob"]) == nil)
        #expect(HandoffClaim.unbacked(reply: Self.promptShaped, tools: []) != nil)
        // Steps that finish inside the turn do not back a claim of later work.
        #expect(HandoffClaim.unbacked(reply: Self.promptShaped, tools: ["web_search", "read_file"]) != nil)
    }
}
