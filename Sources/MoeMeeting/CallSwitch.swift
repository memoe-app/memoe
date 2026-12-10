import Foundation

/// The call window has moved on to a different call, and the meeting being
/// recorded should end there and the next one begin.
///
/// On 2026-12-08 a Meet stand-up ran straight into a Teams call in the same
/// Chrome, which held the microphone the whole time, so the two were one
/// 107-minute meeting: one folder, one title, one roster mixing both calls,
/// and notes that thinned out across the pair. The call window said exactly
/// when it changed — the reader went from Meet's tab to Teams's — but
/// nothing acted on it.
///
/// What counts as a switch is measured against that recording, where the
/// owner flicked between the two tabs before settling:
///
///     Meet …44:43 │ Teams 10 s │ Meet 19 s │ Teams 10 s │ Meet 1 s │
///     Teams 10 s │ Meet 18 s │ Teams from 46:17, and Meet never again
///
/// A glance at another call's tab is ten seconds or so and the old call
/// comes back. So the new call has to be *seen* — front and readable, not
/// merely not contradicted while some other app is in front — for
/// `holdSeconds` with the old one not seen once in between. Time with no
/// call window in front counts for neither side: a person reading Slack in
/// the middle of a Meet has not left it.
///
/// A dropped and rejoined call is the same call (the same Meet address, or
/// Teams again), so it never switches; neither does losing the window.
public struct CallSwitch: Sendable, Equatable {
    /// Seconds the new call must be seen for, with the old one not seen.
    public static let holdSeconds: Double = 30
    /// A gap between two sightings longer than this is not counted as
    /// seen: the window was elsewhere for part of it.
    public static let sightingGap: Double = 5

    public struct Switch: Equatable, Sendable {
        public var from: String
        public var to: String
        /// Where the old call was last seen: the honest edge between them.
        public var lastSeenOld: Double
        /// When the switch was decided.
        public var decidedAt: Double
    }

    /// The call this meeting is recording, once one has been read.
    public private(set) var current: String?
    private var lastSeenCurrent: Double = 0
    private var candidate: String?
    private var candidateSeen: Double = 0
    private var candidateLast: Double?

    public init() {}

    /// Which call a window shows: the platform, and for Meet its meeting
    /// code, which is in the address and stays put for the whole call
    /// (dropping and rejoining keeps it). Teams's and Zoom's web
    /// addresses carry no stable meeting id, so there the platform alone
    /// is the call: moving between two Teams calls is not seen here.
    public static func key(platform: CallPlatform, url: String?) -> String {
        guard platform == .meet, let url, let u = URL(string: url) else { return platform.rawValue }
        let code = u.path.split(separator: "/").first.map(String.init)?.lowercased() ?? ""
        // xxx-yyyy-zzz; anything else (the landing page, a lookup) is just Meet.
        let shaped = code.split(separator: "-").map(\.count) == [3, 4, 3]
        return shaped ? "\(platform.rawValue)/\(code)" : platform.rawValue
    }

    /// One read of the call window at `t` seconds into the meeting: the
    /// call it showed, or nil when none was in front. Returns the switch
    /// the moment it is decided, once.
    public mutating func observe(_ key: String?, at t: Double) -> Switch? {
        guard let key else { return nil }
        guard let now = current else {
            current = key
            lastSeenCurrent = t
            return nil
        }
        if Self.sameCall(key, now) {
            // Back on the call being recorded: whatever was glanced at
            // was a glance. A Meet seen first without its code and then
            // with it (or the reverse) is the same call.
            if key.count > now.count { current = key }
            lastSeenCurrent = t
            candidate = nil; candidateSeen = 0; candidateLast = nil
            return nil
        }
        if let c = candidate, Self.sameCall(c, key) {
            if let last = candidateLast, t - last <= Self.sightingGap { candidateSeen += t - last }
            candidateLast = t
        } else {
            candidate = key; candidateSeen = 0; candidateLast = t
        }
        guard candidateSeen >= Self.holdSeconds else { return nil }
        let decided = Switch(from: now, to: key, lastSeenOld: lastSeenCurrent, decidedAt: t)
        current = key
        lastSeenCurrent = t
        candidate = nil; candidateSeen = 0; candidateLast = nil
        return decided
    }

    /// Two keys name one call when they are equal, or one is a Meet with
    /// no code and the other a Meet with one.
    static func sameCall(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        let pa = a.split(separator: "/").first, pb = b.split(separator: "/").first
        return pa == pb && (!a.contains("/") || !b.contains("/"))
    }
}
