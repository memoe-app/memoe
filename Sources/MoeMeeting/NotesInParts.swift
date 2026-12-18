import Foundation

/// Notes for a meeting too long for the model to read in one go.
///
/// The whole transcript went to the brain as one request, retried once with
/// the identical request. A model with a small context — a local one, or
/// the cheapest tier of some provider — answers an hour's transcript with
/// an error both times, and the meeting is left with no notes for a reason
/// that asking again can never fix. Memoe is not one provider: the request
/// has to fit whatever the person runs.
///
/// Splitting is Meetily's answer (`summary/processor.rs`, MIT) and this is
/// the same idea reshaped: they summarise pieces to prose and summarise the
/// prose, which loses who said what and when. Here every piece is asked for
/// the same typed notes as a whole meeting, and the pieces' JSON is merged
/// — the lists joined in order — with one last small request for a single
/// title and summary, and for the parts' action items and to-dos as one
/// list each, the same work said in two parts written once.
///
/// **Only after the whole-transcript request has failed**, and only for a
/// transcript long enough for length to be the plausible reason. A setup
/// that works today sends exactly what it sent yesterday and costs what it
/// cost; the extra calls are spent only where there were going to be no
/// notes at all. Whether a given provider's failure really is context
/// length is not known here and not asked: the split is tried, and if the
/// pieces fail too the meeting is no worse off.
public enum NotesInParts {

    /// Below this a failure is not about length.
    public static let worthSplitting = 20_000
    /// A piece, in characters: about three thousand tokens, which with the
    /// instructions fits a model with a context of eight thousand.
    public static let pieceCharacters = 12_000
    /// Lines repeated at the start of the next piece, so a sentence cut at
    /// the boundary is read whole by one of them.
    public static let overlapLines = 3

    /// The transcript cut at line ends into pieces no longer than
    /// `limit`. A single line longer than that is its own piece.
    public static func pieces(_ transcript: String, limit: Int = pieceCharacters,
                              overlap: Int = overlapLines) -> [String] {
        let lines = transcript.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard !lines.isEmpty else { return [] }
        var out: [[String]] = []
        var current: [String] = []
        var size = 0
        for line in lines {
            if !current.isEmpty, size + line.count + 1 > limit {
                out.append(current)
                let carried = Array(current.suffix(overlap))
                // Never carry so much that the piece cannot grow.
                current = carried.reduce(0) { $0 + $1.count + 1 } < limit / 4 ? carried : []
                size = current.reduce(0) { $0 + $1.count + 1 }
            }
            current.append(line)
            size += line.count + 1
        }
        if !current.isEmpty { out.append(current) }
        return out.map { $0.joined(separator: "\n") }
    }

    /// What is added to a piece's request.
    public static func partNote(_ i: Int, of n: Int) -> String {
        """
        \n\nThis transcript is part \(i) of \(n) of one long meeting, split because it was too \
        long to read at once. Write the notes for this part only, in the same JSON. Do not \
        mention that it is a part.
        """
    }

    static let listKeys = ["topics", "decisions", "action_items", "todos", "open_questions", "speakers"]

    /// The pieces' replies as one notes object: every list joined in the
    /// order the meeting went, the first title, the summaries one after
    /// another. Nil when no piece gave notes.
    public static func merged(_ replies: [String]) -> [String: Any]? {
        let objects = replies.compactMap { MeetingNotes.jsonObject(in: $0) }
        guard !objects.isEmpty else { return nil }
        var out: [String: Any] = [:]
        out["title"] = objects.compactMap { ($0["title"] as? String).flatMap { $0.isEmpty ? nil : $0 } }.first ?? ""
        out["summary"] = objects.compactMap { $0["summary"] as? String }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        for key in listKeys {
            var seen = Set<String>()
            var list: [Any] = []
            for object in objects {
                for item in (object[key] as? [Any]) ?? [] {
                    // The overlap makes two pieces report the same thing.
                    let mark = (try? JSONSerialization.data(withJSONObject: ["v": item], options: [.sortedKeys]))
                        .flatMap { String(data: $0, encoding: .utf8) } ?? "\(item)"
                    if seen.insert(mark.lowercased()).inserted { list.append(item) }
                }
            }
            out[key] = list
        }
        return out
    }

    static let combineSystem = """
    You are given the notes of the consecutive parts of ONE meeting, as JSON: each part's title \
    and summary, then every part's action items and to-dos together. Reply with JSON only, no \
    prose and no code fence: {"title": "...", "summary": "...", "action_items": [...], \
    "todos": [...]}. The title names the whole meeting in a few words. The summary is three to \
    six sentences on the whole meeting, written to the person whose notes these are as "you", \
    saying nothing about parts. "action_items" is the parts' action items as ONE list: the \
    parts overlap and a long meeting comes back to the same work, so one commitment worded \
    differently in two parts is written once — under the person who took it on, "agreed" if \
    any part shows them agreeing, the higher importance, the latest "when" given. Keep every \
    field of each item ({"who", "what", "when", "status", "importance"}), never invent one, and \
    order the list most important first. Drop an item only when another one already says it. \
    "todos" is the parts' to-dos the same way, leaving out any that an action item now covers.
    """

    /// The notes written piece by piece, as the JSON text a whole-meeting
    /// reply would have been. Nil when it could not be done. `user` builds
    /// the request for one piece of transcript.
    public static func write(transcript: String, brain: MeetingBrain, system: String,
                             user: (String) -> String) async -> (reply: String, parts: Int)? {
        let parts = pieces(transcript)
        guard parts.count > 1 else { return nil }
        var replies: [String] = []
        for (i, part) in parts.enumerated() {
            let ask = NotesRequest(system: system, user: user(part) + partNote(i + 1, of: parts.count))
            // A piece that fails is left out, not fatal: notes for most of
            // a meeting are better than none.
            if let done = try? await ask.run(brain: brain), MeetingNotes.jsonObject(in: done.reply) != nil {
                replies.append(done.reply)
            }
        }
        // More than half of it, or it is not this meeting's notes.
        guard replies.count * 2 > parts.count, var notes = merged(replies) else { return nil }
        if let whole = try? await brain.complete(system: combineSystem, user: combineRequest(replies, merged: notes)),
           let o = MeetingNotes.jsonObject(in: whole) {
            notes = combined(notes, with: o)
        }
        guard let data = try? JSONSerialization.data(withJSONObject: notes),
              let text = String(data: data, encoding: .utf8), MeetingNotes.parse(text) != nil else { return nil }
        return (text, replies.count)
    }

    /// What the last request is shown: each part's title and summary, then
    /// the parts' action items and to-dos as they were merged.
    static func combineRequest(_ replies: [String], merged: [String: Any]) -> String {
        let partSummaries = replies.compactMap { MeetingNotes.jsonObject(in: $0) }.enumerated().map { i, o in
            "Part \(i + 1): \((o["title"] as? String) ?? "") — \((o["summary"] as? String) ?? "")"
        }.joined(separator: "\n")
        let lists: [String: Any] = ["action_items": merged["action_items"] ?? [], "todos": merged["todos"] ?? []]
        let json = (try? JSONSerialization.data(withJSONObject: lists, options: [.sortedKeys]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
        return partSummaries + "\n\nEvery part's action items and to-dos:\n" + json
    }

    /// The merged notes with the last request's answer in them.
    ///
    /// Each part was read on its own, so a long meeting that came back to
    /// one piece of work three times wrote it three times, in three sets of
    /// words, and `merged` only drops a repeat that is word for word the
    /// same. The last request has every part's list in front of it and is
    /// asked for one. Its list is taken only when it is a list of items that
    /// read — a reply that lost them all while the parts had some keeps the
    /// parts' (the code-side merge in `NextSteps.settle` is the backstop
    /// either way).
    static func combined(_ notes: [String: Any], with answer: [String: Any]) -> [String: Any] {
        var notes = notes
        if let t = answer["title"] as? String, !t.isEmpty { notes["title"] = t }
        if let s = answer["summary"] as? String, !s.isEmpty { notes["summary"] = s }
        let had = (notes["action_items"] as? [Any]) ?? []
        if let items = answer["action_items"] as? [Any] {
            let readable = items.filter { item in
                guard let d = item as? [String: Any] else { return false }
                return !((d["what"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if !readable.isEmpty || had.isEmpty { notes["action_items"] = readable }
        }
        if let todos = answer["todos"] as? [Any] {
            let readable = todos.compactMap { $0 as? String }.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            if readable.count == todos.count { notes["todos"] = readable }
        }
        return notes
    }

    /// A model that thinks aloud first: its `<think>…</think>` is not part
    /// of the answer, and a brace inside it used to be taken for the start
    /// of the notes.
    public static func withoutThinking(_ reply: String) -> String {
        var s = reply
        for tag in ["think", "thinking"] {
            while let a = s.range(of: "<\(tag)>", options: .caseInsensitive),
                  let b = s.range(of: "</\(tag)>", options: .caseInsensitive, range: a.upperBound..<s.endIndex) {
                s.removeSubrange(a.lowerBound..<b.upperBound)
            }
        }
        return s
    }
}
