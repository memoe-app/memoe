import CoreAudio
import Foundation

/// Whether the call is coming out of something only its wearer can hear.
///
/// On headphones the microphone hears one person. Nothing on it can be an
/// echo of the call, so no line of theirs may be removed as one — and on
/// loudspeakers the opposite is known from the first second instead of
/// being worked out afterwards from how many lines repeated.
///
/// The idea and the device rules are Anarlog's (`OutputRoute.swift`,
/// MIT), rewritten: conservative on purpose, because calling loudspeakers
/// "headphones" would switch the echo removal off exactly where it is
/// needed. Anything not plainly worn is a loudspeaker.
public enum HeadphoneRoute {

    /// `'hdpn'`: what the built-in output's data source reads with
    /// something in the jack.
    public static let headphoneSource: UInt32 = 0x6864_706E

    /// Pure, so the rules are tested without a device. `transport` is
    /// `AudioDevices.name(forTransport:)`.
    public static func isHeadphones(transport: String, dataSource: UInt32?, name: String, uid: String) -> Bool {
        let text = (name + " " + uid).lowercased()
        switch transport {
        case "built-in":
            return dataSource == headphoneSource || text.contains("headphone")
        case "Bluetooth", "USB":
            // A name that says it is worn, and does not say it is a
            // speaker. "Having an input" proves nothing: once anything has
            // run voice processing every output device reports one.
            let worn = ["airpods", "earpods", "beats", "quietcomfort", "headset", "headphone",
                        "earbud", "buds", "earphone", "wh-", "wf-"]
            let speaker = ["speak", "pill", "soundlink", "soundbar", "homepod", "sonos"]
            if speaker.contains(where: text.contains) { return false }
            return worn.contains(where: text.contains) || bose(text)
        default:
            // HDMI, DisplayPort, AirPlay, virtual, aggregate, unknown.
            return false
        }
    }

    private static func bose(_ text: String) -> Bool {
        text.contains("bose") && text.contains("qc")
    }

    /// The default output, read now. Three property reads.
    public static func current() -> (headphones: Bool, label: String) {
        guard let device = AudioDevices.defaultOutput() else { return (false, "no output") }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSource,
                                              mScope: kAudioObjectPropertyScopeOutput,
                                              mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let source = AudioObjectGetPropertyData(device.id, &addr, 0, nil, &size, &value) == noErr ? value : nil
        return (isHeadphones(transport: device.transport, dataSource: source, name: device.name, uid: device.uid),
                device.label)
    }
}

/// The stretches of a meeting in which the microphone could only hear its
/// wearer, in meeting seconds.
public struct MicIsolation: Equatable, Sendable {
    public private(set) var spans: [ClosedRange<Double>] = []
    private var since: Double?
    /// When the route was first read. Before it nothing is known either way.
    private var firstRead: Double?

    public init() {}

    /// The route as it is at `t`. Returns true when that is a change.
    @discardableResult
    public mutating func note(headphones: Bool, at t: Double) -> Bool {
        if firstRead == nil { firstRead = t }
        if headphones, since == nil { since = t; return true }
        if !headphones, let from = since {
            if t > from { spans.append(from...t) }
            since = nil
            return true
        }
        return false
    }

    public var isIsolatedNow: Bool { since != nil }

    /// Every span, the open one closed at `end`.
    public func ranges(until end: Double) -> [ClosedRange<Double>] {
        guard let from = since, end > from else { return spans }
        return spans + [from...end]
    }

    /// The opposite, and just as known: the stretches in which the route
    /// was read and was **not** headphones — loudspeakers, where the
    /// microphone hears the call (`Timeline.withoutEcho`'s `exposed`).
    /// Nothing before the first reading: an unread route is neither.
    public func exposed(until end: Double) -> [ClosedRange<Double>] {
        guard let start = firstRead, end > start else { return [] }
        var out: [ClosedRange<Double>] = []
        var from = start
        for span in ranges(until: end).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            if span.lowerBound > from { out.append(from...span.lowerBound) }
            from = max(from, span.upperBound)
        }
        if end > from { out.append(from...end) }
        return out
    }

    public static func covers(_ ranges: [ClosedRange<Double>], _ seg: Segment) -> Bool {
        let mid = (seg.start + seg.end) / 2
        return ranges.contains { $0.contains(mid) }
    }
}
