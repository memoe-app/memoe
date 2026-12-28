import Foundation

/// The card in front of every delete `moe_forget` asks for (docs/FORGET.md,
/// "Who says yes"). The app draws it and runs it, so the only yes that
/// deletes anything is a click this process saw: the request that reached
/// the settings bridge names what to delete, never whether the person
/// agreed. The dialog is Moe's own (`moe-confirm`, in this bundle), the one
/// every send goes through, with its own proof of a real click.
enum ForgetCard {
    struct Item: Equatable { let title: String; let when: String }

    /// What the card says. Every item by name; for everything, the count of
    /// each kind.
    static func words(chats: [Item], meetings: [Item], facts: [String], factCount: Int,
                      everything: Bool) -> (headline: String, body: String) {
        let nc = chats.count, nm = meetings.count, nf = everything ? factCount : facts.count
        func n(_ k: Int, _ one: String) -> String { "\(k) \(one)\(k == 1 ? "" : "s")" }
        var lines: [String] = []
        let headline: String
        if everything {
            headline = "Delete everything Memoe remembers?"
            lines.append("Every chat (\(nc)), every fact Moe knows about you (\(nf))"
                         + (nm > 0 ? ", and every meeting (\(nm))." : "."))
            if nm == 0 { lines.append("Meetings are kept.") }
        } else {
            let parts = [nc > 0 ? n(nc, "chat") : "", nf > 0 ? n(nf, "fact") : "",
                         nm > 0 ? n(nm, "meeting") : ""].filter { !$0.isEmpty }
            headline = parts.count == 3 ? "Delete \(parts[0]), \(parts[1]) and \(parts[2])?"
                : "Delete \(parts.joined(separator: " and "))?"
            if nc > 0 { lines.append("Chats:"); lines += chats.map { "• \(clean($0.title)) — \($0.when)" } }
            if nf > 0 { lines.append("Facts:"); lines += facts.map { "• \(clean($0))" } }
            if nm > 0 { lines.append("Meetings:"); lines += meetings.map { "• \(clean($0.title)) — \($0.when)" } }
        }
        if nc > 0 {
            lines.append("")
            lines.append("\(nc == 1 ? "The chat" : "Each chat") goes from all your devices and Away, from "
                         + "search and from Moe's conversation history, with what Moe learned in it.")
        }
        lines.append("This can't be undone.")
        return (headline, lines.joined(separator: "\n"))
    }

    static func clean(_ s: String, _ limit: Int = 110) -> String {
        let flat = s.unicodeScalars.map { scalar -> String in
            let v = scalar.value
            if v < 0x20 || v == 0x7f || (0x2028...0x2029).contains(v) || (0x202a...0x202e).contains(v)
                || (0x2066...0x2069).contains(v) { return " " }
            return String(scalar)
        }.joined()
        let words = flat.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.count <= limit ? words : String(words.prefix(limit - 1)) + "…"
    }

    /// How long the person has to answer.
    static let lifetime: TimeInterval = 600

    /// Shows the card and waits; true only for Delete. Replaced in tests.
    static var ask: (_ headline: String, _ body: String) async -> Bool = { headline, body in
        await runHelper(headline: headline, body: body)
    }

    static func helper() -> URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/moe-confirm")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    private static func runHelper(headline: String, body: String) async -> Bool {
        guard let exe = helper() else {
            Log.write("forget: no card to ask with (moe-confirm is not in this bundle); nothing deleted")
            return false
        }
        let records: [(String, String)] = [
            ("channel", "Memoe"), ("to", "Your memory"), ("body", body), ("tool", "moe_forget"),
            ("service", "Memoe"), ("kind", "send"), ("edit", "no"), ("action", "Delete"),
            ("headline", headline), ("requester", String(ProcessInfo.processInfo.processIdentifier)),
            ("deadline", String(Int(Date().timeIntervalSince1970 + lifetime))),
            ("home", Paths.home.path),
        ]
        var input = Data()
        for (k, v) in records { input.append(Data("\(k)=\(v)".utf8)); input.append(0) }
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = exe
                let pipe = Pipe()
                p.standardInput = pipe
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                do { try p.run() } catch {
                    Log.write("forget: the card did not open: \(error.localizedDescription)")
                    done.resume(returning: false); return
                }
                pipe.fileHandleForWriting.write(input)
                try? pipe.fileHandleForWriting.close()
                p.waitUntilExit()
                done.resume(returning: p.terminationStatus == 0)
            }
        }
    }
}
