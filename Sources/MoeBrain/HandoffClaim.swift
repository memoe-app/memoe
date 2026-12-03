import Foundation

/// A reply that says work is going on after it — "it's running in the
/// background, I'll let you know" — checked against what the turn actually
/// started.
///
/// The owner, on a fresh install signed in with ChatGPT: Moe said it was
/// working on a task and nothing happened. `StallGuard` could not see it: it
/// reads only a closing *promise of imminent work* ("one sec while I…"), and
/// the wording BrainPrompt itself asks for after a hand-off — "say in one
/// line that it is running and that you will tell them when it is done" — is
/// not one. Phrases are a moving target; what the turn ran is not. So this
/// is decided by **structure**: a reply that claims work outlives the turn,
/// from a turn whose steps include nothing that starts such work, is a claim
/// with nothing behind it. The phrase is only how the claim is recognised.
///
/// Provider-agnostic: nothing here knows which model wrote the reply, and
/// the tool names are Hermes's, the same whoever thinks.
public enum HandoffClaim {

    /// Tools that start work which goes on after the turn ends: a helper
    /// (`delegate_task`), something on a clock (`cronjob`,
    /// `cronjob_manage`), and a process left running (`terminal` with
    /// `background`, `process`). The label of the call is not on the wire
    /// as a structured flag, so a `terminal` step counts whatever its
    /// arguments — erring towards not prodding.
    public static let backgroundTools: Set<String> = [
        "delegate_task", "cronjob", "cronjob_manage", "terminal", "process",
    ]

    /// The tool that hands a job to a helper.
    public static func isHandOff(tool: String) -> Bool {
        tool == "delegate_task" || tool.hasSuffix("delegate_task")
    }

    /// Whether any of `tools` (Hermes tool names, in the order the turn ran
    /// them) starts work that outlives the turn.
    public static func startedBackgroundWork(tools: [String]) -> Bool {
        tools.contains { backgroundTools.contains($0) || $0.hasSuffix("delegate_task") }
    }

    /// The sentence that claims work is going on in the background or will
    /// be reported back, or nil. Questions and offers that wait on the
    /// person ("want me to run it in the background?", "if you like I'll
    /// let you know") are not claims; nor is a refusal ("I can't run that in
    /// the background").
    public static func claim(in reply: String) -> String? {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        for sentence in sentences(of: text) {
            guard !sentence.contains("?") else { continue }
            let s = normalised(sentence)
            if offerCues.contains(where: { matches($0, s) }) { continue }
            if negationCues.contains(where: { matches($0, s) }) { continue }
            if claimCues.contains(where: { matches($0, s) }) { return sentence }
        }
        return nil
    }

    /// Fire the one continuation: the reply claims work outlives the turn,
    /// and nothing the turn ran could be doing it.
    public static func unbacked(reply: String, tools: [String]) -> String? {
        guard !startedBackgroundWork(tools: tools), let claim = claim(in: reply) else { return nil }
        return claim
    }

    /// What the brain is sent, once. Worded like `StallGuard.note`, so the
    /// model reads it as the app speaking and not the person.
    public static func note(for claim: String) -> String {
        let quoted = claim.count > 240 ? String(claim.prefix(240)) + "…" : claim
        return """
        (Background note, not from the person: you said "\(quoted)" — but nothing was \
        started this turn that could be doing it: no helper was handed the job and nothing \
        was scheduled. Start it now with the right tool, or do it now, or say plainly that \
        it is not running. Do not mention this note or apologise for the pause.)
        """
    }

    /// Shown, never spoken, when the continuation also ended with nothing
    /// started. Retry is under it.
    public static let unstartedNote = "Moe said it would do this but didn't start."

    // MARK: - The cues

    static let claimCues: [String] = [
        // "it's running in the background", "handed it off in the
        // background", "working on it in the background"
        #"\bin the background\b"#,
        #"\b(background|helper)('s| is) (on it|running|working|going)\b"#,
        // "I'll let you know when it's done", "I'll get back to you",
        // "I'll report back", "I'll keep you posted", "I'll ping you once…"
        #"\bi('ll| will) (let you know|tell you|ping you|message you|notify you|update you|get back to you|come back to you|circle back|report back|keep you (posted|updated|in the loop))\b"#,
        #"\b(you'll|you will) (hear|get) (back )?from me\b"#,
        // "I've started it / kicked it off / set it going / handed it off"
        #"\bi('ve| have) (now )?(started|kicked off|set off|handed off|passed off|set (it|that|this) (going|off|running))\b"#,
        #"\bi('ve| have) (now )?(kicked|set|handed|passed) (it|that|this|the [a-z]+) (off|going|over)\b"#,
        // "It's running now", "it is underway"
        #"\b(it's|it is|that's|that is|this is) (now )?(running|underway|under way|in progress|being (done|handled|worked on))\b"#,
    ]

    /// An offer or a condition: the next move is the person's.
    static let offerCues: [String] = [
        #"\bwant me to\b"#, #"\bshould i\b"#, #"\bshall i\b"#, #"\bwould you like\b"#,
        #"\bif (you|that|so)\b"#, #"\bhappy to\b"#, #"\bi can\b"#, #"\bi could\b"#,
        #"\bsay the word\b"#, #"\bjust say\b"#, #"\btell me\b"#,
    ]

    /// Saying it is NOT running is not a claim that it is.
    static let negationCues: [String] = [
        #"\b(can't|cannot|can not|couldn't|wasn't|isn't|is not|not|never|no longer)\b"#,
    ]

    static func matches(_ pattern: String, _ s: String) -> Bool {
        s.range(of: pattern, options: .regularExpression) != nil
    }

    /// Sentences, split after ". ", "! ", "… " and at line breaks.
    static func sentences(of text: String) -> [String] {
        var out: [String] = []
        for line in text.components(separatedBy: "\n") {
            var current = ""
            let chars = Array(line)
            for (i, ch) in chars.enumerated() {
                current.append(ch)
                if ".!…".contains(ch), i + 1 < chars.count, chars[i + 1].isWhitespace {
                    out.append(current.trimmingCharacters(in: .whitespaces))
                    current = ""
                }
            }
            let rest = current.trimmingCharacters(in: .whitespaces)
            if !rest.isEmpty { out.append(rest) }
        }
        return out.filter { !$0.isEmpty }
    }

    static func normalised(_ s: String) -> String {
        s.lowercased()
            .replacingOccurrences(of: "’", with: "'")
            .replacingOccurrences(of: "‘", with: "'")
    }
}
