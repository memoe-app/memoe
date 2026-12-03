/// How fast Moe speaks its answers, the same everywhere it speaks: the
/// notch, the popped-out chat, a voice conversation, a reply read aloud.
///
/// Applied as the audio plays (a time-pitch stage between the voice and the
/// speakers), so it changes a reply already being spoken and keeps the
/// voice's pitch. Every voice renders faster than it speaks, so 2× never
/// runs ahead of it.
public enum SpeakingSpeed {
    public static let choices: [Double] = [1, 1.2, 1.5, 1.7, 2]

    /// Anything outside what is offered is held to it.
    public static func clamped(_ rate: Double) -> Double {
        guard rate.isFinite else { return 1 }
        return min(max(rate, 0.5), 2)
    }

    /// The next choice up, round to 1× after 2×. A value that is not a
    /// choice moves to the first choice above it.
    public static func next(after rate: Double) -> Double {
        choices.first { $0 > rate + 0.001 } ?? choices[0]
    }

    /// "1×", "1.2×", "1.5×".
    public static func label(_ rate: Double) -> String {
        let r = (clamped(rate) * 10).rounded() / 10
        return r == r.rounded() ? "\(Int(r))×" : "\(r)×"
    }
}
