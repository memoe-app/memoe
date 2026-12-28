import Foundation

/// The second line of a row in the Chat list, and the time beside its name
/// (the owner's pick, 2026-12-25: "C", the list with previews).
public enum ConversationPreview {

    /// The last thing said, on one line with its markdown taken off, so a
    /// row never shows `**` or a table's pipes. "" when nothing was.
    public static func line(_ convo: ConversationStore.Conversation) -> String {
        guard let turn = convo.turns.last(where: { $0.role != .system && $0.hasContent }) else { return "" }
        let said = plain(turn.text)
        if said.isEmpty { return (turn.attachments ?? []).isEmpty ? "" : "Attachment" }
        return turn.role == .you ? "You: " + said : said
    }

    static func plain(_ text: String) -> String {
        var out: [String] = []
        var length = 0
        var inCode = false
        for raw in text.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") { inCode.toggle(); continue }
            if !inCode {
                // A table's ruling, or a horizontal one: no words in it.
                if line.allSatisfy({ "|-:=*_ ".contains($0) }) { continue }
                line = line.replacingOccurrences(of: #"^(#{1,6}\s+|>\s*|[-*+]\s+|\d+[.)]\s+)"#, with: "",
                                                 options: .regularExpression)
                line = line.replacingOccurrences(of: #"!?\[([^\]]*)\]\([^)]*\)"#, with: "$1",
                                                 options: .regularExpression)
                line = line.replacingOccurrences(of: "**", with: "").replacingOccurrences(of: "`", with: "")
                if line.hasPrefix("|") {
                    line = line.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }.joined(separator: ", ")
                }
            }
            guard !line.isEmpty else { continue }
            out.append(line)
            length += line.count
            if length > 140 { break }      // one line of a narrow list
        }
        return String(out.joined(separator: " ").prefix(160))
    }

    /// The clock today, "Yesterday", the weekday for the last week, then the
    /// date, with its year once that is not this one.
    public static func when(_ at: Date, now: Date = Date(), calendar: Calendar = .current,
                            locale: Locale = .current) -> String {
        let f = DateFormatter()
        f.calendar = calendar
        f.timeZone = calendar.timeZone
        f.locale = locale
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: at),
                                           to: calendar.startOfDay(for: now)).day ?? 0
        if days <= 0 {
            f.dateStyle = .none
            f.timeStyle = .short
        } else if days == 1 {
            f.dateStyle = .medium
            f.timeStyle = .none
            f.doesRelativeDateFormatting = true
            // Relative to the real today; a test's `now` is not it.
            if !calendar.isDateInYesterday(at) { return "Yesterday" }
        } else if days < 7 {
            f.setLocalizedDateFormatFromTemplate("EEEE")
        } else if calendar.component(.year, from: at) == calendar.component(.year, from: now) {
            f.setLocalizedDateFormatFromTemplate("MMMd")
        } else {
            f.setLocalizedDateFormatFromTemplate("MMMdyyyy")
        }
        return f.string(from: at)
    }
}
