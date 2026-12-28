import Foundation
import MoeChat

/// The copies of what was said that are not the conversation itself
/// (docs/FORGET.md, "Everything else"). Deleting a chat takes its words out
/// of them:
///
/// - `logs/moe.log` and `moe.log.1`: the `→`, `←` and `heard:` lines whose
///   words are the chat's;
/// - `history/<day>.md`, the diary every turn used to be appended to. Nothing
///   ever read it back — the chats are the conversation store — so it is no
///   longer written, and what is left of it keeps only what a chat still on
///   this Mac said;
///
/// What was drawn from the chat's Hermes sessions — the background feed,
/// promises, situations, Noted — goes with them (claimstore forget.py).
enum Scrub {
    private static let queue = DispatchQueue(label: "moe.scrub")
    static var log: (String) -> Void = { Log.write($0) }

    static var diary: URL { Paths.home.appendingPathComponent("history", isDirectory: true) }
    static var marker: URL { Paths.ledger.appendingPathComponent("scrub-v1.done") }

    /// A chat is being deleted: these were its words.
    static func thread(_ id: String, words: [String]) {
        let said = Set(words.map(key).filter { $0.count >= 4 })
        guard !said.isEmpty else { return }
        queue.async {
            Log.rewrite { line in said.contains(logWords(line) ?? "") ? nil : line }
            pruneDiary { said.contains($0) }
        }
    }

    /// Once: the diary keeps only what live chats said; the log keeps no
    /// words of chats already deleted.
    static func sweep(conversations: ConversationStore, wait: Bool = false) {
        guard !FileManager.default.fileExists(atPath: marker.path) else { return }
        let live = Set(conversations.all().flatMap { $0.turns.map { key($0.text) } })
        let work = {
            let dropped = pruneDiary { !live.contains($0) }
            Log.rewrite { line in
                guard let w = logWords(line), !live.contains(w) else { return line }
                return nil
            }
            try? FileManager.default.createDirectory(at: marker.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: marker.path, contents: Data())
            log("forget: the old diary and log keep only what live chats said (\(dropped) diary lines gone)")
        }
        if wait { queue.sync(execute: work) } else { queue.async(execute: work) }
    }

    /// Everything: the diary whole, and every line of words in the log.
    static func everything(wait: Bool = false) {
        let work = {
            try? FileManager.default.removeItem(at: diary)
            Log.rewrite { logWords($0) == nil ? $0 : nil }
        }
        if wait { queue.sync(execute: work) } else { queue.async(execute: work) }
    }

    static func key(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// The words of a log line that carries some: `→ …`, `← …`, `heard: …`.
    static func logWords(_ line: String) -> String? {
        guard let close = line.firstIndex(of: "]") else { return nil }
        let rest = line[line.index(after: close)...].drop(while: { $0 == " " })
        for prefix in ["→ ", "← ", "heard: "] where rest.hasPrefix(prefix) {
            return key(String(rest.dropFirst(prefix.count)))
        }
        return nil
    }

    /// Drops every diary entry whose words `drop` says; a day left empty
    /// goes. Returns how many entries went.
    @discardableResult
    static func pruneDiary(_ drop: (String) -> Bool) -> Int {
        let fm = FileManager.default
        guard let days = try? fm.contentsOfDirectory(at: diary, includingPropertiesForKeys: nil) else { return 0 }
        var gone = 0
        for day in days where day.pathExtension == "md" {
            guard let text = try? String(contentsOf: day, encoding: .utf8) else { continue }
            // "# day\n\n" then entries "**HH:mm · Who** — words\n\n".
            let parts = text.components(separatedBy: "\n\n**")
            var kept = [parts[0]]
            for part in parts.dropFirst() {
                let entry = "**" + part
                let words = entry.range(of: "** — ").map { String(entry[$0.upperBound...]) } ?? ""
                let plain = words.replacingOccurrences(of: #" _\(attached: .*\)_$"#, with: "",
                                                       options: .regularExpression)
                if drop(key(plain)) { gone += 1 } else { kept.append(part) }
            }
            if kept.count == 1 { try? fm.removeItem(at: day) }
            else if kept.count != parts.count {
                try? kept.joined(separator: "\n\n**").write(to: day, atomically: true, encoding: .utf8)
            }
        }
        return gone
    }
}
