import Foundation

/// What a meeting's notes may say about who: **names, "you", or plainly
/// nobody in particular — never a voice's number.** docs/MEETING-ACCURACY.md,
/// step 7.
///
/// The transcript numbers the voices it could not name ("them (speaker 2)"),
/// and the model writing the notes was told to keep calling them that. So
/// the notes did: on the owner's own saved meetings, sixteen summaries carry
/// "speaker N" — action items owned by "**them (speaker 1)**", "You and
/// them (speaker 1) reviewed…". A number is a label for a cluster of sound,
/// not a person anyone reading the notes can act on, and a guessed name is
/// worse. So, after the model and after every naming pass:
///
///  * each mention of a voice in the prose becomes its name when the voice
///    has one by now, and "someone on the call" when it does not;
///  * each action item's owner carries a confidence (`OwnerConfidence`):
///    sure when it is you, a name the person gave, or the call's light;
///    likely for any other name the meeting itself supports; unsure for an
///    unnamed voice, an empty owner, or a name nothing in the meeting
///    mentions. An unsure owner is shown as "Someone on the call";
///  * the finished `summary.md` goes through `scrub` last, the refusal
///    every other path to the page passes through.
///
/// An item's `who` keeps the voice it came from ("them (speaker 2)") only as
/// the link a later naming follows (`SpeakerRename`): it is never what a
/// page shows (`ActionItem.owner`).
public enum NotesContract {

    public static let someone = "someone on the call"

    /// A voice's number in any of the forms it reaches prose in: "them
    /// (speaker 2)", "speaker 2", "Speaker 2", "speaker #2".
    static let voiceNumber = try! NSRegularExpression(
        pattern: #"(?<![\p{L}\p{N}])them \(speaker\s*#?(\d+)\)|(?<![\p{L}\p{N}])speaker\s*#?(\d+)(?![\p{L}\p{N}])"#,
        options: [.caseInsensitive])

    /// True when the text names a voice by its number.
    public static func mentionsAVoiceNumber(_ text: String) -> Bool {
        voiceNumber.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Every piece of the notes that still names a voice by its number:
    /// the validator. Empty is the contract kept.
    public static func violations(_ notes: MeetingNotes) -> [String] {
        var all = [notes.title, notes.summary] + notes.decisions + notes.todos + notes.openQuestions
        for t in notes.topics { all += [t.heading] + t.points }
        for item in notes.actionItems { all += [item.label, item.what, item.when] }
        return all.filter(mentionsAVoiceNumber)
    }

    /// Each voice number in `text` as its name, or as "someone on the call"
    /// — with a capital where it opens a sentence.
    public static func scrub(_ text: String, names: SpeakerNameBook = SpeakerNameBook()) -> String {
        let ns = text as NSString
        var out = ""
        var at = 0
        for m in voiceNumber.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: at, length: m.range.location - at))
            let digits = [1, 2].compactMap { i -> String? in
                let r = m.range(at: i)
                return r.location == NSNotFound ? nil : ns.substring(with: r)
            }.first
            var said = digits.flatMap(Int.init).flatMap { names.name(for: $0) } ?? someone
            if said == someone, opensSentence(out) { said = "Someone on the call" }
            out += said
            at = m.range.location + m.range.length
        }
        out += ns.substring(from: at)
        return out
    }

    /// Whether what came before ends a sentence, or is a list dash, a
    /// heading or an emphasis mark opening one.
    static func opensSentence(_ before: String) -> Bool {
        let t = before.trimmingCharacters(in: .whitespaces)
        guard let last = t.last else { return true }
        return ".!?\n-:_*#".contains(last)
    }

    /// The notes with the contract kept. `transcript` and `invited` are what
    /// a name the model gave an owner must be found in to be more than a
    /// guess; `youName` is the owner's own name, which is "you".
    public static func enforce(_ notes: MeetingNotes, names: SpeakerNameBook, transcript: String = "",
                               invited: [String] = [], youName: String? = nil) -> MeetingNotes {
        var notes = notes
        func r(_ t: String) -> String { scrub(t, names: names) }
        notes.title = r(notes.title)
        notes.summary = r(notes.summary)
        notes.decisions = notes.decisions.map(r)
        notes.todos = notes.todos.map(r)
        notes.openQuestions = notes.openQuestions.map(r)
        notes.topics = notes.topics.map { MeetingNotes.Topic(heading: r($0.heading), points: $0.points.map(r)) }
        let said = " " + MeetingAttendee.fold(transcript).split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .joined(separator: " ") + " "
        notes.actionItems = notes.actionItems.map { item in
            var item = item
            item.what = r(item.what)
            item.when = r(item.when)
            let (who, confidence) = owner(item.who, names: names, said: said, invited: invited, youName: youName)
            item.who = who
            item.ownerConfidence = confidence
            return item
        }
        return notes
    }

    /// An owner as the notes may keep it, and how sure that is.
    static func owner(_ raw: String, names: SpeakerNameBook, said: String, invited: [String],
                      youName: String?) -> (String, MeetingNotes.OwnerConfidence) {
        let who = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let folded = MeetingAttendee.fold(who)
        if ["you", "me", "i"].contains(folded) { return ("you", .sure) }
        if let youName, !folded.isEmpty, folded == MeetingAttendee.fold(youName) { return ("you", .sure) }
        // A voice, by number: its name if it has one by now.
        if let n = voice(in: who) {
            guard let name = names.name(for: n), let entry = names.entry(for: n) else { return (who, .unsure) }
            return (name, confidence(of: entry))
        }
        if folded.isEmpty || MeetingNotes.ActionItem.nobody.contains(folded) { return (who, .unsure) }
        // A voice's name: as sure as that voice's naming.
        if let n = names.speaker(named: who), let entry = names.entry(for: n) { return (who, confidence(of: entry)) }
        // A name the meeting itself mentions, or the invite: likely. One it
        // does not: a guess, and the notes do not guess.
        let first = folded.split(separator: " ").first.map(String.init) ?? folded
        let invitedFirst = invited.map { MeetingAttendee.fold($0).split(separator: " ").first.map(String.init) ?? "" }
        if said.contains(" " + folded + " ") || said.contains(" " + first + " ") || invitedFirst.contains(first) {
            return (who, .likely)
        }
        return (who, .unsure)
    }

    static func confidence(of entry: SpeakerName) -> MeetingNotes.OwnerConfidence {
        if entry.confidence == .unsure { return .unsure }
        switch entry.source {
        case .user, .platform: return .sure
        case .calendar, .transcript, .voice: return entry.confidence == .confirmed ? .sure : .likely
        }
    }

    /// The N of "them (speaker N)" / "speaker N", when that is all `who` is.
    public static func voice(in who: String) -> Int? {
        let ns = who as NSString
        guard let m = voiceNumber.firstMatch(in: who, range: NSRange(location: 0, length: ns.length)),
              m.range.location == 0, m.range.length == ns.length else { return nil }
        for i in [1, 2] where m.range(at: i).location != NSNotFound {
            return Int(ns.substring(with: m.range(at: i)))
        }
        return nil
    }
}
