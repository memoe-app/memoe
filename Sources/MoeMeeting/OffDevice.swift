import Foundation

// "Not on this computer": a conversation Memoe can only hear through the
// Mac's own microphone — people in the room, or a phone call on the
// person's phone — and what changes when it is one.
//
// The owner, 2026-12-08: "sometimes you record meetings where the audio is
// not through the actual computer … a phone call on my phone. I'm just
// trying to record it with my computer." Memoe treated every recording as a
// call on this Mac: everything the microphone heard was "you" live, the
// warning about missing call audio was written for a broken call, and a
// meeting that was partly a call and partly not (two Telegram/WhatsApp
// calls on 2026-12-07) got no help telling the voices apart at all — the
// notes said "who said what is inferred".
//
// Nothing here touches audio, files or the UI, so all of it is tested
// (Tests/MoeMeetingTests/OffDeviceTests.swift).

/// Where the conversation being recorded is happening.
public enum MeetingPlace: String, Codable, CaseIterable, Sendable {
    /// A call on this Mac: its audio comes out of the Mac and is recorded
    /// on its own, apart from the microphone. What every meeting was
    /// assumed to be.
    case thisMac
    /// People in the room with the person, heard through the microphone.
    case room
    /// A phone call on the person's phone, heard through the microphone —
    /// the person, and the caller through the phone's speaker.
    case phone

    /// One microphone carries everyone: the two places that are not a call
    /// on this Mac.
    public var isOneMicrophone: Bool { self != .thisMac }

    /// The answer as the person gave it, for the island and the record.
    public var answer: String {
        switch self {
        case .thisMac: return "It's a call on this Mac"
        case .room: return "People in the room"
        case .phone: return "A phone call on my phone"
        }
    }
}

/// What to do when Memoe hears a conversation only on the microphone.
/// Settings › Meeting Capture › "When I'm not on a call on this Mac".
public enum OffDevicePolicy: String, Codable, CaseIterable, Sendable {
    /// Ask once, on the island (the default).
    case ask
    /// Treat it as people in the room without asking.
    case room
    /// Treat it as a phone call without asking.
    case phone

    public var label: String {
        switch self {
        case .ask: return "Ask me"
        case .room: return "Always people in the room"
        case .phone: return "Always a phone call"
        }
    }

    /// The place this setting answers for the person, when it does.
    public var place: MeetingPlace? {
        switch self {
        case .ask: return nil
        case .room: return .room
        case .phone: return .phone
        }
    }
}

/// When to ask "I only hear this Mac's microphone. What's happening?"
///
/// The trigger has to be positive evidence, never "no call audio" alone: a
/// quiet stretch of a real call has no call audio either, and so does a
/// webinar the person talks over. So it asks only when, over the last
/// `window` seconds, the microphone heard speech for `micSpeech` seconds or
/// more, the call audio carried at most `callSound`, and there was no call
/// on this Mac to explain it — no call app holding the microphone or
/// playing, no call window seen, nothing else playing sound. Anything
/// playing is `TapWatch`'s case (a call whose audio is not reaching Memoe),
/// not this one.
///
/// Fed once a second with the meeting's running totals; it keeps its own
/// short history so it can measure the window without the caller doing so.
public struct OffDeviceWatch: Equatable, Sendable {
    public static let window: Double = 45
    public static let micSpeech: Double = 20
    public static let callSound: Double = 1

    /// One observation: the meeting clock and the running totals.
    struct Sample: Equatable, Sendable {
        var at: Double
        var micSeconds: Double
        var callSeconds: Double
        var callPresent: Bool
    }
    private var samples: [Sample] = []
    /// Asked (or answered by the setting) once; never again this meeting.
    public private(set) var decided = false

    public init() {}

    /// Whether this is the moment to ask (or, with a setting that answers
    /// for the person, to decide). True at most once per meeting.
    ///
    /// - micSoundSeconds / callSoundSeconds: running totals of each
    ///   stream carrying sound (`ChannelHealth`).
    /// - callPresent: a call app, a call window, or anything else playing
    ///   sound at this moment.
    public mutating func observe(at now: Double, micSoundSeconds: Double, callSoundSeconds: Double,
                                 callPresent: Bool) -> Bool {
        guard !decided else { return false }
        samples.append(Sample(at: now, micSeconds: micSoundSeconds, callSeconds: callSoundSeconds,
                              callPresent: callPresent))
        samples.removeAll { now - $0.at > Self.window + 1 }
        guard now >= Self.window, let first = samples.first, now - first.at >= Self.window - 1 else { return false }
        guard !samples.contains(where: \.callPresent) else { return false }
        let mic = micSoundSeconds - first.micSeconds
        let call = callSoundSeconds - first.callSeconds
        guard mic >= Self.micSpeech, call <= Self.callSound else { return false }
        decided = true
        return true
    }

    /// The question was put another way (the person chose before Memoe
    /// asked, from the meeting's menu): do not ask it again.
    public mutating func settle() { decided = true }
}

/// The words around the question and the two answers that need more said.
public enum OffDeviceCopy {
    public static let question = "I only hear this Mac's microphone. What's happening?"

    /// Said once the person picks "A phone call on my phone". Plain words,
    /// the way a recorder that clips to a phone says it: whether a call may
    /// be recorded is the person's to settle with the caller.
    public static let phoneConsent =
        "Recording a phone call: let the other person know you're recording. "
        + "In some places you need their agreement first."

    /// And how to get a better recording next time: an iPhone call answered
    /// on the Mac gives Memoe the caller and the person on separate streams.
    public static let phoneTip =
        "Tip: take the call on this Mac instead (iPhone calls can ring on your Mac), "
        + "and Moe hears both sides clearly."

    /// What the notes are told about the place, when the person said or the
    /// setting did. Empty for a call on this Mac, which is the default the
    /// whole prompt is written for.
    ///
    /// `ownerFound` is whether the person's own voice was recognised among
    /// the ones told apart; `voices` how many were.
    public static func notesLine(_ place: MeetingPlace?, voices: Int?, ownerFound: Bool) -> String {
        switch place {
        case nil, .thisMac?:
            return ""
        case .room?:
            return """
            \n\nThe person said this was a conversation with people in the room, recorded on \
            this Mac's microphone — not a call, and not a recording fault. Do not say the \
            speakers "could not be told apart" or that who said what is "inferred"; where a \
            voice is numbered, call it by its number.
            """
        case .phone?:
            let other = ownerFound && voices == 2
                ? "The other voice is the caller, heard through the phone's speaker: call them \"the caller\" unless a name is given."
                : "Voices other than the person's are the caller or callers, heard through the phone's speaker."
            return """
            \n\nThe person said this was a phone call on their phone, recorded on this Mac's \
            microphone — not a call on the computer, and not a recording fault. \(other) \
            Do not say the speakers "could not be told apart" or that who said what is \
            "inferred".
            """
        }
    }
}

/// Stretches of a meeting with no call audio in them, long enough to be a
/// conversation of their own on the microphone.
///
/// A meeting that is partly a call on this Mac and partly not — a Telegram
/// call whose audio stopped reaching Memoe halfway, then a phone call on
/// speaker — is neither a call nor a room end to end, and so got neither
/// treatment. These are the room-shaped parts of it: where the call stream
/// said nothing for `minimum` seconds or more and the microphone said
/// plenty.
public enum CallLessStretches {
    /// Ninety seconds: a far end that listens for a minute while the person
    /// explains something is ordinary on a call, and is not a room.
    public static let minimum: Double = 90
    /// And the microphone has to have talked for a third of it.
    public static let micShare: Double = 1.0 / 3

    /// `call` and `mic` are each stream's recognised words (the meeting
    /// clock); `duration` the meeting's length.
    public static func find(call: [TimedToken], mic: [TimedToken], duration: Double,
                            minimum: Double = minimum) -> [ClosedRange<Double>] {
        guard duration > 0 else { return [] }
        var gaps: [ClosedRange<Double>] = []
        var cursor = 0.0
        for token in call.sorted(by: { $0.start < $1.start }) {
            if token.start - cursor >= minimum { gaps.append(cursor...token.start) }
            cursor = Swift.max(cursor, token.end)
        }
        if duration - cursor >= minimum { gaps.append(cursor...duration) }
        return gaps.filter { gap in
            let spoken = mic.filter { gap.contains($0.start) }.reduce(0.0) { $0 + Swift.max(0, $1.end - $1.start) }
            return spoken >= (gap.upperBound - gap.lowerBound) * micShare
        }
    }
}

/// Which microphone lines, while a room or a phone call is being recorded,
/// are known to be the person's own voice.
///
/// On a call on this Mac the microphone is the person and nobody else, so
/// every line on it is "You". In a room it is everyone, and calling each of
/// them "You" until the meeting ends is wrong about most of them. So a
/// line is "Someone" until its own audio scores as the person's voice
/// (`MeetingOwnerVoice`, the floor `RoomOwner` uses after the call), one
/// line at a time, oldest first, and only lines long enough to judge.
public struct LiveOwnerCheck: Equatable, Sendable {
    /// Shorter than this is a "yeah", not a voice to judge.
    public static let shortest: Double = 1.5
    /// And at most this much of a line is read: enough for a voice.
    public static let longest: Double = 8
    public private(set) var heard: [ClosedRange<Double>] = []
    private var checked: Set<Double> = []

    public init() {}

    /// The next microphone line to judge, if any: settled, the person's
    /// stream, long enough, not judged before.
    public func next(_ lines: [Segment]) -> Segment? {
        lines.first { $0.speaker.isYou && $0.end - $0.start >= Self.shortest && !checked.contains($0.start) }
    }

    /// The line's score against the person's voice; nil when there was
    /// nothing to compare with.
    public mutating func record(_ line: Segment, score: Float?) {
        checked.insert(line.start)
        if let score, score >= RoomOwner.floor { heard.append(line.start...line.end) }
    }

    /// Whether the line starting at `start` is known to be the person's.
    public func isOwner(_ start: Double) -> Bool { heard.contains { $0.contains(start) } }
}

/// One call from the Mac's Phone call history (iPhone calls relayed to it).
public struct PhoneCall: Equatable, Sendable {
    public var start: Date
    public var seconds: Double
    /// The contact's name as the history keeps it, when it does.
    public var name: String?
    /// The number or address.
    public var address: String?
    public var answered: Bool

    public init(start: Date, seconds: Double, name: String?, address: String?, answered: Bool) {
        self.start = start; self.seconds = seconds; self.name = name; self.address = address
        self.answered = answered
    }

    /// What to offer the person: the name, else the number.
    public var label: String? {
        for v in [name, address] {
            if let v = v?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty { return v }
        }
        return nil
    }
}

/// Which call in the history this recording was, if one plainly was.
///
/// Offered to the person to confirm, never set on its own: the history says
/// a call happened, not that the voice on the recording is that caller's.
public enum PhoneCallMatch {
    /// The call and the recording overlap for at least half of the shorter.
    public static let overlap: Double = 0.5

    public static func best(_ calls: [PhoneCall], meetingStart: Date, duration: Double) -> PhoneCall? {
        let m0 = meetingStart.timeIntervalSince1970, m1 = m0 + duration
        let scored = calls.compactMap { call -> (PhoneCall, Double)? in
            guard call.answered, call.seconds > 0, call.label != nil else { return nil }
            let c0 = call.start.timeIntervalSince1970, c1 = c0 + call.seconds
            let shared = Swift.min(m1, c1) - Swift.max(m0, c0)
            let shorter = Swift.min(duration, call.seconds)
            guard shorter > 0, shared >= shorter * overlap else { return nil }
            return (call, shared)
        }
        // Two calls that both fit is not "plainly one": offer neither.
        guard scored.count == 1 else { return nil }
        return scored[0].0
    }
}
