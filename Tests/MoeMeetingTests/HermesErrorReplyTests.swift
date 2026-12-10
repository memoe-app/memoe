import Foundation
import Testing
@testable import MoeMeeting

/// Hermes's failed-turn notices are errors, never a caption or a note.
///
/// **To watch it go red:** take any `gateway.errors` alternative out of
/// `HermesErrorReply.pattern` (the walk below fails on that key), or make
/// `matches` return false (every check fails).
struct HermesErrorReplyTests {

    /// The pinned Hermes, found the way the edge's `test_channel_email` finds
    /// it: `HERMES_AGENT_DIR`, else `~/.hermes/hermes-agent`.
    static var localeFile: URL {
        let env = ProcessInfo.processInfo.environment["HERMES_AGENT_DIR"] ?? ""
        let root = env.isEmpty
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".hermes/hermes-agent")
            : URL(fileURLWithPath: env)
        return root.appendingPathComponent("locales/en.yaml")
    }

    static var hasLocale: Bool { FileManager.default.fileExists(atPath: localeFile.path) }

    /// `gateway.errors` keys that are a PIECE of a message — the same set the
    /// edge's test keeps. A key added upstream is in neither list and fails.
    static let fragments: Set<String> = ["processing_incomplete", "empty_response_model_label", "hint_auth",
                                         "hint_quota", "hint_overloaded", "hint_rate_limited",
                                         "hint_usage_limit_resets", "hint_usage_limit", "hint_rejected"]

    /// `gateway.errors` keys that never come back as a reply — the edge's
    /// `NOT_A_REPLY`. `workspace_recreated` (upstream v1.0.0, pin a95b46d004)
    /// is a desktop toast: Hermes publishes it as a `notification.show` event
    /// with a 15 s ttl, never as the text of a turn.
    static let notReplies: Set<String> = ["workspace_recreated"]

    /// A value for every `{placeholder}`, as the edge's `_Sample` fills them.
    static let sample: [String: String] = ["minutes": "15", "remaining": "5", "window": "5 minutes",
                                           "action": "restarting", "error": "timeout", "model": "a model",
                                           "reason": " (the model stopped answering)", "error_type": "ValueError",
                                           "error_detail": "boom\nat line 3", "hint": " You are being rate-limited.",
                                           "count": "3", "detail": "", "path": "/tmp/x", "relogin": "hermes login",
                                           "hours": "3"]

    /// `gateway.errors` out of the locale file: the block under `  errors:`
    /// inside top-level `gateway:`, one `key: "value"` per line. A small
    /// reader rather than a YAML library — the block is flat, and a shape
    /// it cannot read fails the count below instead of passing on nothing.
    static func gatewayErrors(_ text: String) -> [String: String] {
        var out: [String: String] = [:]
        var inGateway = false, inErrors = false
        for raw in text.components(separatedBy: "\n") {
            let indent = raw.prefix(while: { $0 == " " }).count
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if indent == 0 { inGateway = line == "gateway:"; inErrors = false; continue }
            guard inGateway else { continue }
            if indent == 2 { inErrors = line == "errors:"; continue }
            guard inErrors, indent == 4, let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[..<colon])
            var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count >= 2 {
                value = String(value.dropFirst().dropLast())
                value = value.replacingOccurrences(of: "\\n", with: "\n")
                    .replacingOccurrences(of: "\\\"", with: "\"")
                    .replacingOccurrences(of: "\\\\", with: "\\")
            } else if value.hasPrefix("'"), value.hasSuffix("'"), value.count >= 2 {
                value = String(value.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'")
            }
            out[key] = value
        }
        return out
    }

    static func fill(_ template: String) -> String {
        var s = template
        while let open = s.range(of: "{"), let close = s.range(of: "}", range: open.upperBound..<s.endIndex) {
            let name = String(s[open.upperBound..<close.lowerBound])
            s.replaceSubrange(open.lowerBound..<close.upperBound, with: sample[name] ?? "x")
        }
        return s
    }

    @Test(.enabled(if: HermesErrorReplyTests.hasLocale, "no pinned Hermes checkout to read the strings from"))
    func everyWholeMessageUnderGatewayErrorsIsAnError() throws {
        let text = try String(contentsOf: Self.localeFile, encoding: .utf8)
        let errors = Self.gatewayErrors(text)
        #expect(errors.count >= 20 && Self.fragments.isSubset(of: Set(errors.keys)), "\(errors.keys.sorted())")
        for key in Set(errors.keys).subtracting(Self.fragments).subtracting(Self.notReplies).sorted() {
            let filled = Self.fill(errors[key]!)
            #expect(HermesErrorReply.matches(filled), "gateway.errors.\(key) would be taken as a reply: \(filled)")
        }
    }

    /// The two captions of 2026-12-09, and older wordings a Mac on an earlier
    /// pin still sends — checked without any Hermes on disk.
    @Test func theNoticesAreErrorsWithoutAHermesToRead() {
        #expect(HermesErrorReply.matches("⚠️ Processing completed but no response was generated. "
                                         + "This may be a transient error — try sending your message again."))
        #expect(HermesErrorReply.matches("  ⚠ Processing completed but no response was generated. Try again.\n"))
        #expect(HermesErrorReply.matches("⚠️ Something went wrong and I couldn't finish this reply. Use /retry to try again."))
        #expect(HermesErrorReply.matches("Sorry, I encountered an error."))
        #expect(HermesErrorReply.matches("Sorry, I encountered an error (ValueError).\nboom\nTry again or use /reset to start a fresh session."))
        #expect(HermesErrorReply.matches("⏳ Turn setup stalled with no agent activity and was cancelled. Please resend your message."))
    }

    /// Real captions and notes that share a word or a mark are answers.
    @Test func realAnswersAreNot() {
        for answer in ["A slide titled Q3 plan, revenue up 12%.",
                       "⚠ A dashboard showing a red warning: build failed on main.",
                       "KEEP: A spreadsheet of regional targets, North at 94.7%.",
                       "Sorry, I encountered an error in the deck — slide 4 is missing.",
                       "The team agreed processing completed but no response was generated by the vendor.",
                       ""] {
            #expect(!HermesErrorReply.matches(answer), "\(answer)")
        }
    }

    /// A caption request that threw leaves the picture uncaptioned, and an
    /// uncaptioned picture is owed a caption before the notes; one the model
    /// said was nothing (and was kept because it was asked for) is not.
    @Test func anErroredCaptionIsOwedAgain() {
        let errored = CaptureRecord(file: "shots/001.jpg", kind: .screenshot, at: 10, trigger: .auto, reason: "decision")
        var done = CaptureRecord(file: "shots/002.jpg", kind: .screenshot, at: 20, trigger: .auto, reason: "decision")
        done.caption = "A slide titled Plan."
        let asked = CaptureRecord(file: "shots/003.jpg", kind: .screenshot, at: 30, trigger: .user, reason: "")
        #expect(CaptionBackfill.owed([errored, done, asked], skipping: ["shots/003.jpg"]).map(\.file) == ["shots/001.jpg"])
    }
}
