import Foundation

/// A meeting's action items as the person reads them: **one list, theirs
/// first.**
///
/// The notes gave the owner two parallel lists — "Action items" and "To do"
/// — fifteen to twenty-two lines a meeting, about seventy on a full day, and
/// most of it other people's work: of the twenty-one from one stand-up on
/// 2026-12-17, one was his. The lines were all true; the shape made him read
/// every one of them to find his own. So every page that shows the notes
/// shows this instead:
///
///  * **Yours** — what the owner took on, most important first. At most
///    `shownLimit` are shown; the rest are kept, folded under "N more",
///    never dropped. The cap is here, in code, and not only asked of the
///    model: a prompt is a wish, and a model that ignores it must still not
///    put fifteen lines on top of the page.
///  * **Asked of you** — what someone asked of the owner that he did not
///    clearly agree to. His to decide, so it is set apart from what he owes.
///  * **Others** — everyone else's, by person, and then what nobody took
///    (the old "To do", with anything an owned item already covers taken
///    out). Folded in the app, a compact block after his in a document.
///
/// Built from `MeetingNotes` as it is on disk, so a record written before
/// any of this — no `status`, no `importance` — reads the same way: every
/// item agreed, all ordinary, in the order written.
public struct NextSteps: Equatable, Sendable {

    /// How many of the owner's own are shown before the rest fold.
    public static let shownLimit = 5

    public struct Step: Equatable, Sendable {
        /// Its place in `MeetingNotes.actionItems` — what a tick needs. Nil
        /// for work nobody took, which has nothing to tick.
        public var index: Int?
        /// The heading it is shown under: "You", a name, "Someone on the
        /// call", or `nobody`.
        public var who: String
        /// What, and by when.
        public var text: String
        public var reminded: Bool
        /// "12:04 · “I can get the sheet over by Friday”", when there is one.
        public var evidence: String?
        public var weight: Int
        public var asked: Bool
    }

    public struct Group: Equatable, Sendable {
        public var who: String
        public var steps: [Step]
    }

    /// Who an item is shown under when its owner is not known.
    public static let someone = "Someone on the call"
    /// The heading for work the meeting said needs doing that nobody took on.
    public static let nobody = "Nobody took these"

    /// The owner's own, most important first. All of them.
    public var yours: [Step]
    /// Asked of the owner, not agreed.
    public var asked: [Step]
    /// Everyone else's, by person in the order they first appear; then an
    /// owner nobody could name; then what nobody took.
    public var others: [Group]

    /// The owner's that are shown.
    public var shown: [Step] { Array(yours.prefix(Self.shownLimit)) }
    /// The owner's that are kept, folded under "N more".
    public var folded: [Step] { Array(yours.dropFirst(Self.shownLimit)) }
    public var othersCount: Int { others.reduce(0) { $0 + $1.steps.count } }
    public var isEmpty: Bool { yours.isEmpty && asked.isEmpty && others.isEmpty }

    public init(_ notes: MeetingNotes) {
        func text(_ item: MeetingNotes.ActionItem) -> String {
            item.what + (item.when.isEmpty ? "" : " — by \(item.when)")
        }
        func step(_ i: Int, _ item: MeetingNotes.ActionItem, who: String) -> Step {
            Step(index: i, who: who, text: text(item), reminded: item.reminded == true,
                 evidence: MeetingPage.evidence(item), weight: item.weight, asked: item.isAsked)
        }
        // Most important first; the notes' own order within a weight.
        func ranked(_ steps: [Step]) -> [Step] {
            steps.enumerated().sorted { (-$0.element.weight, $0.offset) < (-$1.element.weight, $1.offset) }.map(\.element)
        }
        var yours: [Step] = [], asked: [Step] = []
        var order: [String] = []
        var byWho: [String: [Step]] = [:]
        for (i, item) in notes.actionItems.enumerated() {
            if item.owner == "You" {
                if item.isAsked { asked.append(step(i, item, who: "You")) }
                else { yours.append(step(i, item, who: "You")) }
                continue
            }
            let who = item.owner.isEmpty ? Self.someone : item.owner
            if byWho[who] == nil { order.append(who) }
            var s = step(i, item, who: who)
            if s.asked { s.text += " (asked, not agreed)" }
            byWho[who, default: []].append(s)
        }
        // An unknown owner after the named ones.
        order.sort { ($0 == Self.someone ? 1 : 0) < ($1 == Self.someone ? 1 : 0) }
        var others = order.map { Group(who: $0, steps: ranked(byWho[$0] ?? [])) }
        let unowned = Self.unclaimed(notes.todos, against: notes.actionItems)
            .map { Step(index: nil, who: Self.nobody, text: $0, reminded: false, evidence: nil, weight: 1, asked: false) }
        if !unowned.isEmpty { others.append(Group(who: Self.nobody, steps: unowned)) }
        self.yours = ranked(yours)
        self.asked = ranked(asked)
        self.others = others
    }

    /// The to-dos that are not already somebody's action item. The model is
    /// told a task goes in one list or the other, and the owner's notes
    /// show it putting the same work in both.
    public static func unclaimed(_ todos: [String], against items: [MeetingNotes.ActionItem]) -> [String] {
        var kept: [MeetingNotes.ActionItem] = []
        var out: [String] = []
        for todo in todos {
            let probe = MeetingNotes.ActionItem(who: "", what: todo, when: "")
            if items.contains(where: { ActionItemScan.sameTask($0, probe, requireSameOwner: false) }) { continue }
            if kept.contains(where: { ActionItemScan.sameTask($0, probe, requireSameOwner: false) }) { continue }
            kept.append(probe)
            out.append(todo)
        }
        return out
    }

    // MARK: Written out

    /// The section of `summary.md`: the owner's, the asked, the rest.
    public var markdown: String {
        var md = ""
        if !yours.isEmpty {
            md += "## Your next steps\n\n" + shown.map { "- \($0.text)" }.joined(separator: "\n") + "\n\n"
            if !folded.isEmpty {
                md += "**\(folded.count) more of yours**\n\n" + folded.map { "- \($0.text)" }.joined(separator: "\n") + "\n\n"
            }
        }
        if !asked.isEmpty {
            md += "## Asked of you\n\n_Asked of you in the meeting; you did not clearly take these on._\n\n"
                + asked.map { "- \($0.text)" }.joined(separator: "\n") + "\n\n"
        }
        if !others.isEmpty {
            md += "## \(yours.isEmpty && asked.isEmpty ? "Next steps" : "Everyone else")\n\n"
                + others.map { "- **\($0.who)**: " + $0.steps.map(\.text).joined(separator: "; ") }
                    .joined(separator: "\n") + "\n\n"
        }
        return md
    }

    /// "2 more of yours · 3 asked of you · 9 for others": what a short view
    /// that shows only the owner's first few leaves out. Nil when nothing is.
    public var restLine: String? {
        var parts: [String] = []
        if !folded.isEmpty { parts.append("\(folded.count) more of yours") }
        if !asked.isEmpty { parts.append("\(asked.count) asked of you") }
        let n = othersCount
        if n > 0 { parts.append("\(n) for others") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: Settling a fresh list

    /// The notes' action items as they are saved: repeats merged, to-dos an
    /// owned item already covers taken out, and the list in the order it is
    /// read — the owner's by importance, then what was asked of him, then
    /// everyone else's. Run after every writing of the notes, whichever path
    /// wrote them (whole, in parts, again from the page), so a model that
    /// ignored the prompt's ranking or repeated itself still lands here.
    public static func settle(_ notes: MeetingNotes) -> MeetingNotes {
        var notes = notes
        let merged = ActionItemScan.merge(notes.actionItems, [])
        func group(_ item: MeetingNotes.ActionItem) -> Int { item.isYours ? 0 : item.owner == "You" ? 1 : 2 }
        notes.actionItems = merged.enumerated()
            .sorted { (group($0.element), -$0.element.weight, $0.offset) < (group($1.element), -$1.element.weight, $1.offset) }
            .map(\.element)
        notes.todos = unclaimed(notes.todos, against: notes.actionItems)
        return notes
    }
}
