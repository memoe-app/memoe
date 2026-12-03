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
/// title and summary.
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
    You are given the notes of the consecutive parts of ONE meeting, as JSON. Reply with JSON \
    only, no prose and no code fence: {"title": "...", "summary": "..."}. The title names the \
    whole meeting in a few words. The summary is three to six sentences on the whole meeting, \
    written to the person whose notes these are as "you", saying nothing about parts.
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
        let partSummaries = replies.compactMap { MeetingNotes.jsonObject(in: $0) }.enumerated().map { i, o in
            "Part \(i + 1): \((o["title"] as? String) ?? "") — \((o["summary"] as? String) ?? "")"
        }.joined(separator: "\n")
        if let whole = try? await brain.complete(system: combineSystem, user: partSummaries),
           let o = MeetingNotes.jsonObject(in: whole) {
            if let t = o["title"] as? String, !t.isEmpty { notes["title"] = t }
            if let s = o["summary"] as? String, !s.isEmpty { notes["summary"] = s }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: notes),
              let text = String(data: data, encoding: .utf8), MeetingNotes.parse(text) != nil else { return nil }
        return (text, replies.count)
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
