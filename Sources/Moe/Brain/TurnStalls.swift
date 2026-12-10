import Foundation

/// Turns Moe ended because nothing real came back (`TurnProgress`,
/// `HermesBrain.stallLocked`), and turns it sent again because the model
/// said nothing at all (`FirstAnswer`), kept where Settings › Activity reads
/// them. This file is the stuck-turn record: when, how long, which provider
/// — never a word of the turn.
///
/// Beside `brain-trouble.json` on purpose, and not in it: brain trouble is a
/// failure the person must *do* something about, cleared by the next turn
/// that works. A stall is a fact about one turn — the person was told in the
/// chat, and Retry is under it — so it is kept as history, the last
/// `keep` of them, and nothing clears it. The words of the turn are never
/// stored: when, for how long, on which provider, and which conversation.
enum TurnStalls {

    struct Entry: Codable, Equatable {
        var at: Date
        /// How long nothing real had arrived when the turn was ended.
        var quietSeconds: Int
        /// A step Hermes said was running was still open at the end.
        var stepOpen: Bool
        /// Hermes's provider slug — never a model name.
        var provider: String
        /// Some of the answer had arrived before it went quiet.
        var partial: Bool
        /// The conversation it happened in, when the brain knew it.
        var thread: String = ""
        /// Nil: the turn was ended (`HermesBrain.stallLocked`). `retried`:
        /// nothing at all had come from the model, so the turn was sent
        /// again, once (`FirstAnswer`). Optional so every entry written
        /// before this field existed still reads.
        var kind: String? = nil

        static let retried = "retried"
        var wasRetried: Bool { kind == Self.retried }
    }

    static let keep = 20

    /// `~/Library/Application Support/Moe/hermes/turn-stalls.json`.
    static var storeURL: URL { Paths.home.appendingPathComponent("hermes/turn-stalls.json") }

    static func record(_ entry: Entry, at url: URL? = nil) {
        let url = url ?? storeURL
        var all = read(at: url)
        all.append(entry)
        if all.count > keep { all.removeFirst(all.count - keep) }
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        guard let data = try? enc.encode(all) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                 withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    static func read(at url: URL? = nil) -> [Entry] {
        let url = url ?? storeURL
        guard let data = try? Data(contentsOf: url) else { return [] }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return (try? dec.decode([Entry].self, from: data)) ?? []
    }
}
