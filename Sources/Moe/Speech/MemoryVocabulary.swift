import Foundation
import MoeDictation

/// Feeds the names in Moe's memory into the vocabulary the speech engines
/// boost with, so a free (on-device) install hears the people and things it
/// already knows about without anyone typing them into vocabulary.txt.
///
/// Before this the boost ran only when it had terms, and on a free install it
/// almost never did: vocabulary.txt starts empty, the learned spellings come
/// from dictation (hidden), and Contacts was a switch on a hidden tab. Memory
/// is the one list every install grows by itself.
///
/// Always on, because it asks for nothing: these are files Moe wrote, on this
/// Mac, and reading them is a handful of small files with no model call and
/// no permission. What is kept is `MemoryNames.extract` (pure, tested); this
/// file only reads and caches. The cache is `vocabulary-memory.txt` in Moe's
/// home, mode 0600, written only when the names change — so the boost's
/// spotter, which rebuilds when its term list changes, rebuilds about once a
/// day, after the nightly crawl, not once a refresh.
enum MemoryVocabulary {

    static let refreshInterval: TimeInterval = 60 * 60

    static var cacheURL: URL { Config.homeDir.appendingPathComponent(Vocabulary.memoryFile) }

    /// The memory files read, in no particular order: Hermes's own two and
    /// the profile's settled ones. Not questions.md, check.md or archive.md —
    /// open questions, unconfirmed lines and the past are not names Moe knows.
    static func sources(memoryDir: URL = Paths.memory, hermesDir: URL = HermesMemory.dir()) -> [URL] {
        let profile = memoryDir.appendingPathComponent("profile", isDirectory: true)
        return [hermesDir.appendingPathComponent("USER.md"), hermesDir.appendingPathComponent("MEMORY.md")]
            + ["people", "identity", "threads", "summary", "voice", "preferences"]
                .map { profile.appendingPathComponent("\($0).md") }
    }

    private static let queue = DispatchQueue(label: "moe.memory-vocabulary", qos: .utility)
    private static var timer: DispatchSourceTimer?

    /// Refresh now and then hourly, off the caller's thread. `changed` runs
    /// after a refresh that rewrote the cache — the app uses it to build the
    /// boost's spotter for the new names before a turn needs it, since a turn
    /// that finds no spotter at all builds one while the person waits.
    static func start(changed: @escaping @Sendable () -> Void = {}) {
        queue.async {
            if refresh().changed { changed() }
            guard timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + refreshInterval, repeating: refreshInterval, leeway: .seconds(60))
            t.setEventHandler { if refresh().changed { changed() } }
            t.resume()
            timer = t
        }
    }

    /// Read the files, and rewrite the cache when the names differ from it.
    /// Returns the names, and whether the cache was rewritten.
    @discardableResult
    static func refresh(sources: [URL] = MemoryVocabulary.sources(), cache: URL = MemoryVocabulary.cacheURL,
                        common: CommonWords = .system) -> (names: [String], changed: Bool) {
        let texts = sources.compactMap { try? String(contentsOf: $0, encoding: .utf8) }
        let names = MemoryNames.extract(texts, common: common)
        let body = header + names.joined(separator: "\n") + (names.isEmpty ? "" : "\n")
        let current = try? String(contentsOf: cache, encoding: .utf8)
        guard current != body else { return (names, false) }
        do {
            try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try body.write(to: cache, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cache.path)
            // The count only: which names is nobody's business but the person's.
            Log.write("memory vocabulary: \(names.count) names from what Moe remembers")
        } catch {
            Log.write("memory vocabulary: could not write the cache (\(error.localizedDescription))")
            return (names, false)
        }
        return (names, true)
    }

    static let header = """
    # Names from what Moe remembers, refreshed by Moe. Don't edit — put your
    # own spellings in vocabulary.txt, which wins over this file.

    """
}
