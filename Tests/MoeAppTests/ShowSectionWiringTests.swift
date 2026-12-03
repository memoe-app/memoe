import Foundation
import Testing

/// Every request to show a main-window section names a section that exists.
/// `MainWindow` looks the name up with `Section(rawValue:)` and does nothing
/// when it finds none, so a misspelt one is silent: on 2026-12-03 both
/// "Ask Moe about this" buttons posted "chat" for a section named "Chat",
/// filled a draft, and showed nobody anything. Reads the source, because the
/// window is not built in tests; red with the old Conductor put back.
struct ShowSectionWiringTests {

    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    @Test func everySpelledSectionNameIsARealSection() throws {
        let window = try String(contentsOf: Self.root.appendingPathComponent("Sources/Moe/MainWindow.swift"),
                                encoding: .utf8)
        let caseRx = try NSRegularExpression(pattern: #"case \w+ = "([^"]+)""#)
        let real = Set(caseRx.matches(in: window, range: NSRange(window.startIndex..., in: window))
            .compactMap { Range($0.range(at: 1), in: window).map { String(window[$0]) } })
        #expect(real.contains("Chat") && real.count > 10, "could not read the sections")

        let postRx = try NSRegularExpression(pattern: #"\"section\":\s*\"([^"]+)\""#)
        var bad: [String] = []
        let sources = Self.root.appendingPathComponent("Sources/Moe")
        let walker = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        while let url = walker?.nextObject() as? URL {
            guard url.pathExtension == "swift", let text = try? String(contentsOf: url, encoding: .utf8)
            else { continue }
            for m in postRx.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let r = Range(m.range(at: 1), in: text) else { continue }
                let name = String(text[r])
                if !real.contains(name) { bad.append("\(url.lastPathComponent): \"\(name)\"") }
            }
        }
        #expect(bad.isEmpty, "sections that do not exist: \(bad)")
    }

    @Test func askMoeAboutAMeetingOpensTheChatWindow() throws {
        let c = try String(contentsOf: Self.root.appendingPathComponent("Sources/Moe/Conductor.swift"),
                           encoding: .utf8)
        let one = try #require(c.range(of: "func askAboutMeeting(_ record: MeetingRecord) {"))
        let tail = c[one.upperBound...].prefix(1200)
        #expect(tail.contains("showMainWindow(at: .chat)"), "Ask Moe about this does not bring Chat up")
    }
}
