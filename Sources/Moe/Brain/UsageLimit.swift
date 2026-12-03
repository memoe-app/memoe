import Foundation

/// **A plan's usage limit, and when it lifts** — for every provider.
///
/// Until 2026-11-25 a plan that had run out for the next few hours read as
/// "busy right now, ask me again in a few minutes": `BrainTrouble` matched
/// "rate limit" and said its one temporary sentence, while the provider had
/// named the moment the limit lifts and Hermes had carried it
/// (`agent/error_classifier.py`, `error_context["reset_at"]`). Asking again
/// in a few minutes then failed the same way, again and again.
///
/// The reset reaches Moe two ways: as `failure_resets_at` (epoch seconds) on
/// a pin that carries Hermes's error descriptor across the api_server
/// boundary, and — on today's pin, which drops it — in the error's own words
/// ("resets Sep 26 at 10pm", "try again in 2h 13m", "resets in 3h"). Both
/// are read here; neither is invented when absent.
enum UsageLimit {

    /// When the limit lifts.
    enum Lifts: Equatable {
        /// A moment, as an instant.
        case at(Date)
        /// A moment in the provider's own words ("Sep 26 at 10pm"), when it
        /// names a clock time this side cannot place without guessing a day.
        case said(String)
        case unknown
    }

    /// Words that mean a plan or quota window ran out, not a burst. Lower-case.
    static let capMarkers = [
        "usage limit", "usage_limit", "weekly limit", "daily limit", "monthly limit",
        "hourly limit", "5-hour limit", "session limit", "plan limit", "limit reached",
        "hit your limit", "reached your limit", "quota exceeded", "exceeded your quota",
        "usage cap", "out of messages",
    ]

    static func isCap(_ message: String) -> Bool {
        let m = message.lowercased()
        return capMarkers.contains { m.contains($0) }
    }

    /// When it lifts, from the structured stamp first, then the words.
    static func lifts(in message: String, resetsAt epoch: Double? = nil, now: Date = Date()) -> Lifts {
        if let epoch, epoch > now.timeIntervalSince1970 { return .at(Date(timeIntervalSince1970: epoch)) }
        let m = message.replacingOccurrences(of: #"\s*\([A-Za-z_]+/[A-Za-z_/]+\)"#, with: "", options: .regularExpression)
        // A duration: "try again in 2h 13m", "resets in 3 hours", "retry after 120 seconds".
        let durationRE = #"(?i)\b(?:try again|retry|resets?|available|lifts?)\s+(?:in|after)\s+((?:\d+(?:\.\d+)?\s*(?:d|days?|h|hrs?|hours?|m|mins?|minutes?|s|secs?|seconds?)\b[\s,and]*)+)"#
        if let r = m.range(of: durationRE, options: .regularExpression) {
            let phrase = String(m[r])
            if let secs = seconds(in: phrase), secs > 0 { return .at(now.addingTimeInterval(secs)) }
        }
        // A moment: "resets Sep 26 at 10pm", "resets at 3:40 PM", "try again at 5:21 PM".
        let momentRE = #"(?i)\b(?:resets?|try again|available again|lifts?)\s+(?:at\s+|on\s+)?((?:[A-Z][a-z]{2,8}\.?\s+\d{1,2}(?:,\s*\d{4})?\s+(?:at\s+)?)?\d{1,2}(?::\d{2})?\s*(?:[ap]\.?m\.?)?)"#
        if let r = m.range(of: momentRE, options: .regularExpression) {
            let whole = String(m[r])
            if let lead = whole.range(of: #"(?i)^(?:resets?|try again|available again|lifts?)\s+(?:at\s+|on\s+)?"#,
                                      options: .regularExpression) {
                let words = whole[lead.upperBound...].trimmingCharacters(in: .whitespaces)
                // A bare number with no clock or month is not a time.
                if words.contains(":") || words.lowercased().contains("m") { return .said(words) }
            }
        }
        return .unknown
    }

    /// Total seconds in "2h 13m", "3 hours", "120 seconds", "1 day 2 hours".
    static func seconds(in phrase: String) -> TimeInterval? {
        let re = try! NSRegularExpression(pattern: #"(\d+(?:\.\d+)?)\s*(d|days?|h|hrs?|hours?|m|mins?|minutes?|s|secs?|seconds?)\b"#,
                                          options: .caseInsensitive)
        let ns = phrase as NSString
        var total: TimeInterval = 0
        var any = false
        for match in re.matches(in: phrase, range: NSRange(location: 0, length: ns.length)) {
            guard let n = Double(ns.substring(with: match.range(at: 1))) else { continue }
            let unit = ns.substring(with: match.range(at: 2)).lowercased()
            let scale: TimeInterval = unit.hasPrefix("d") ? 86_400 : unit.hasPrefix("h") ? 3_600
                : unit.hasPrefix("m") ? 60 : 1
            total += n * scale
            any = true
        }
        return any ? total : nil
    }

    /// "at 3:40 PM", "tomorrow at 9:05 AM", "in about 20 minutes",
    /// "Sep 26 at 10pm" — in the Mac's own time zone.
    static func when(_ lifts: Lifts, now: Date = Date(), calendar: Calendar = .current,
                     locale: Locale = .current) -> String? {
        switch lifts {
        case .unknown: return nil
        case .said(let words):
            let first = words.first
            return (first?.isNumber ?? false) ? "at \(words)" : words
        case .at(let date):
            let left = date.timeIntervalSince(now)
            if left < 60 * 60 {
                let mins = max(1, Int((left / 60).rounded(.up)))
                return mins == 1 ? "in about a minute" : "in about \(mins) minutes"
            }
            let f = DateFormatter()
            f.locale = locale
            f.timeZone = calendar.timeZone
            f.dateStyle = .none
            f.timeStyle = .short
            let clock = f.string(from: date)
            if calendar.isDate(date, inSameDayAs: now) { return "at \(clock)" }
            if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
               calendar.isDate(date, inSameDayAs: tomorrow) { return "tomorrow at \(clock)" }
            f.setLocalizedDateFormatFromTemplate("MMMd")
            return "\(f.string(from: date)) at \(clock)"
        }
    }

    /// What the person reads when their plan's limit is the reason, or a
    /// rate limit came with the moment it lifts. Nil when the message is
    /// neither — the caller says what it already said.
    static func sentence(_ message: String, provider: BrainProviderKind, resetsAt: Double? = nil,
                         now: Date = Date()) -> String? {
        let cap = isCap(message)
        let lifts = lifts(in: message, resetsAt: resetsAt, now: now)
        let when = when(lifts, now: now)
        let who = provider.shortName
        let switchNow = "To keep going now, switch to another plan or key in Settings › Brain."
        if cap {
            guard let when else {
                return BrainTrouble.opening("You've reached the usage limit on \(who). It lifts later — \(who) didn't say when. \(switchNow)")
            }
            return BrainTrouble.opening("You've reached the usage limit on \(who). It lifts \(when). \(switchNow)")
        }
        guard let when else { return nil }
        return BrainTrouble.opening("\(who) is limiting how fast I can ask right now. Ask me again \(when).")
    }
}
