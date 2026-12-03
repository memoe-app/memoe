import Foundation

/// Moments the microphone stopped giving us anything, counted as they
/// happen.
///
/// A Bluetooth headset drops out: the link hiccups, the device delivers
/// buffers of exact zeros for a few hundred milliseconds, or delivers
/// nothing at all and then carries on. Nobody hears it happen, and the
/// transcript is simply missing a word there. Anarlog's capture watches for
/// this and says so; Memoe recorded it in silence.
///
/// Two signatures, both only after the stream has carried real sound (so
/// the device's start-up zeros are not one) and never while off the record:
///
/// - **A run of exact zeros between 0.2 and 3 seconds.** A real microphone
///   is never exactly zero — there is always a little noise. Longer than
///   three seconds is someone pressing mute on their headset, which is a
///   choice, not a fault.
/// - **A stall:** the next buffer arrives more than 0.3 seconds after the
///   last one should have ended. (Under 30 s; longer is a device change,
///   which the route watch already notes.)
public struct MicDropouts: Equatable, Sendable {
    public static let shortestRun = 0.2
    public static let longestRun = 3.0
    public static let shortestStall = 0.3
    public static let longestStall = 30.0

    public private(set) var count = 0
    public private(set) var seconds = 0.0
    /// The stalls alone. With echo cancellation on, the microphone is
    /// suppressed to silence on purpose while the other side talks, so a
    /// run of zeros is not evidence of anything and only these count
    /// (`onlyStalls`).
    public private(set) var stalls = 0
    public private(set) var stallSeconds = 0.0

    private var sounded = false
    private var zeroRun = 0
    private var lastArrival: Date?
    private var lastDuration = 0.0
    private let rate: Double

    public init(rate: Double = meetingSampleRate) { self.rate = rate }

    public mutating func feed(_ samples: UnsafeBufferPointer<Float>, at now: Date, muted: Bool) {
        defer { lastArrival = now; lastDuration = Double(samples.count) / rate }
        if muted { endRun(); zeroRun = 0; return }
        if sounded, let last = lastArrival {
            let late = now.timeIntervalSince(last) - lastDuration
            if late >= Self.shortestStall, late < Self.longestStall {
                count += 1; seconds += late; stalls += 1; stallSeconds += late
            }
        }
        for s in samples {
            if s == 0 {
                if sounded { zeroRun += 1 }
            } else {
                endRun()
                sounded = true
            }
        }
    }

    /// The end of the meeting: a run still open is judged like any other.
    public mutating func finish() { endRun() }

    private mutating func endRun() {
        let length = Double(zeroRun) / rate
        if length >= Self.shortestRun, length <= Self.longestRun { count += 1; seconds += length }
        zeroRun = 0
    }

    /// The same count with the runs of zeros left out.
    public var onlyStalls: MicDropouts {
        var copy = self
        copy.count = stalls; copy.seconds = stallSeconds
        return copy
    }

    /// Worth a line in the notes: three or more, or two seconds in all.
    public var isWorthSaying: Bool { count >= 3 || seconds >= 2 }

    /// The line in the notes, or nil.
    public func note(headset: Bool) -> String? {
        guard isWorthSaying else { return nil }
        let times = count == 1 ? "once" : "\(count) times"
        let length = seconds < 1 ? "under a second" : String(format: "about %.0f s", seconds.rounded())
        return "Your microphone dropped out \(times) (\(length) in all), so the transcript may be missing words there."
            + (headset ? " Wireless headsets do this; a wired microphone or the Mac's own does not." : "")
    }
}
