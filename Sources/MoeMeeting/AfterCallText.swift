import Foundation

/// The after-call text: the whole recording of one stream recognised again in
/// one pass, put in place of what the live pass wrote.
///
/// The live pass reads ten-second windows cut at pauses, so a word that
/// straddles a cut, or a name said once in a window with no context around
/// it, is read with half the evidence it had. Read whole, the same model on
/// the same audio does better, and it is cheap: about eight seconds for a
/// 46-minute stream on Apple silicon (docs/MEETING-ACCURACY.md).
///
/// It is trusted only where the live pass already heard speech. The live
/// pass gates every window on speech energy and drops lines a recogniser
/// invents over quiet audio (the echo-cancelled microphone still carries the
/// far end faintly); a whole-stream pass has no such gate, so its words are
/// kept only inside the stretches the live pass kept, and the live words stand
/// wherever the full pass came back with nothing — or with much less — for a
/// stretch. Nothing it says can add a line the live pass refused, and nothing
/// it fails to say can remove one.
public enum AfterCallText {

    /// Live words closer than this belong to one stretch.
    public static let joinGap = 1.5
    /// A stretch reaches this far either side of its first and last word, so
    /// a word the full pass times slightly differently still lands in it.
    public static let pad = 0.6
    /// The full pass must give a stretch at least this share of the live
    /// pass's tokens, or the live tokens stand. A whole-stream decode that
    /// skipped a sentence must not take the sentence with it.
    public static let minShare = 0.5

    public struct Merge: Equatable, Sendable {
        public var tokens: [TimedToken]
        /// Stretches whose words now come from the full pass.
        public var replaced: Int
        /// Stretches that kept the live words.
        public var kept: Int
    }

    /// The live pass's speech, as stretches on the meeting clock.
    static func stretches(_ live: [TimedToken]) -> [(range: ClosedRange<Double>, tokens: [TimedToken])] {
        var out: [(range: ClosedRange<Double>, tokens: [TimedToken])] = []
        for tok in live.sorted(by: { $0.start < $1.start }) {
            if let last = out.last, tok.start - last.range.upperBound <= joinGap {
                out[out.count - 1].range = last.range.lowerBound...Swift.max(last.range.upperBound, tok.end)
                out[out.count - 1].tokens.append(tok)
            } else {
                out.append((tok.start...Swift.max(tok.start, tok.end), [tok]))
            }
        }
        return out
    }

    /// `live` and `full` are one stream's tokens on the meeting clock.
    public static func merge(live: [TimedToken], full: [TimedToken]) -> Merge {
        let sortedFull = full.sorted { $0.start < $1.start }
        var out: [TimedToken] = []
        var replaced = 0, kept = 0
        var from = 0
        for s in stretches(live) {
            let lo = s.range.lowerBound - pad, hi = s.range.upperBound + pad
            // Full tokens whose middle falls in the padded stretch.
            while from < sortedFull.count, (sortedFull[from].start + sortedFull[from].end) / 2 < lo { from += 1 }
            var i = from
            var inside: [TimedToken] = []
            while i < sortedFull.count, (sortedFull[i].start + sortedFull[i].end) / 2 <= hi {
                inside.append(sortedFull[i]); i += 1
            }
            if !inside.isEmpty, Double(inside.count) >= minShare * Double(s.tokens.count) {
                out += inside
                replaced += 1
                from = i
            } else {
                out += s.tokens
                kept += 1
            }
        }
        return Merge(tokens: out.sorted { $0.start < $1.start }, replaced: replaced, kept: kept)
    }
}
