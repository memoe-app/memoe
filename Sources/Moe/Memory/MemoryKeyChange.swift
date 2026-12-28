import Foundation
import MoeLedger

/// Changing the memory key (docs/FORGET.md, "The memory key").
///
/// Everything Moe knows about the person — facts, profile, brief, the asks
/// at the start of each turn — is sealed under one long-lived key,
/// `moe:memory`. The ledger is append-only, so an old version of any of it
/// can never be removed; it can only be made unreadable, by destroying the
/// key it was sealed under. That is this:
///
/// 1. **minted** — a new key is current, the old one retired (it still
///    opens, nothing is unreadable for a moment);
/// 2. **sent** — the old wrapped copies at the edge are dropped and the new
///    key goes to every device;
/// 3. **resealed** — every live fact and the newest copy of every document
///    are written again under the new key (claimstore `reseal-memory`);
/// 4. **done** — once every other device has written under the new key
///    (Away says so with `machine/memory-epoch`), the old key is destroyed
///    and named in the keyring's `destroyed`, so no device can hand it back,
///    and the others are told to destroy it too.
///
/// Step 4 waits as long as it must: destroying early would leave unreadable
/// whatever a device that had not switched wrote meanwhile. Each step is
/// recorded before the next starts, so a quit or crash resumes.
enum MemoryKeyChange {
    struct Journal: Codable, Equatable {
        var phase: String          // minted | sent | resealed
        var old: String
        var new: String
        var started: Date
    }

    static var url: URL { Paths.ledger.appendingPathComponent("memory-key-change.json") }
    /// Present when the person asked for the change and it has not started.
    static var requested: URL { Paths.ledger.appendingPathComponent("memory-key-change.requested") }
    private static let queue = DispatchQueue(label: "moe.memory-key-change")
    static var log: (String) -> Void = { Log.write($0) }

    /// What the steps need; replaced in tests.
    struct World {
        var rotate: () throws -> (old: String, new: String)
        var destroy: (String) throws -> Bool
        var replaceAtEdge: () -> Bool
        var holders: () -> [String]?
        /// claimstore `reseal-memory`: true when it finished.
        var reseal: () -> Bool
        /// claimstore `memory-epoch-status`: the devices that have written
        /// under the key with this fingerprint; nil when it cannot tell.
        var confirmed: (String) -> Set<String>?
        /// claimstore `memory-epoch-complete <old>`.
        var announce: (String) -> Bool
    }

    static func load(_ at: URL = url) -> Journal? {
        (try? Data(contentsOf: at)).flatMap { try? JSONDecoder().decode(Journal.self, from: $0) }
    }

    static func save(_ j: Journal?, _ at: URL = url) {
        guard let j else { try? FileManager.default.removeItem(at: at); return }
        guard let data = try? JSONEncoder().encode(j) else { return }
        try? FileManager.default.createDirectory(at: at.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: at, options: .atomic)
    }

    /// Ask for a change (Delete everything; the person's own request).
    static func request(at: URL = requested) {
        try? FileManager.default.createDirectory(at: at.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: at.path, contents: Data())
    }

    /// Start one if asked, and carry any change in progress as far as it can
    /// go now. Safe to call as often as liked.
    static func advance(_ world: World, at: URL = url, asked: URL = requested, wait: Bool = false) {
        let work = { _ = step(world, at: at, asked: asked) }
        if wait { queue.sync(execute: work) } else { queue.async(execute: work) }
    }

    /// The state machine, one pass. Returns the phase it stopped in ("" when
    /// there is nothing in progress).
    @discardableResult
    static func step(_ world: World, at: URL, asked: URL) -> String {
        var journal = load(at)
        if journal == nil {
            guard FileManager.default.fileExists(atPath: asked.path) else { return "" }
            do {
                let (old, new) = try world.rotate()
                journal = Journal(phase: "minted", old: old, new: new, started: Date())
                save(journal, at)
                try? FileManager.default.removeItem(at: asked)
                log("memory key: changed on this Mac; the old one still opens until every device has moved")
            } catch {
                log("memory key: could not change it: \(error)")
                return ""
            }
        }
        guard var j = journal else { return "" }
        if j.phase == "minted" {
            guard world.replaceAtEdge() else { return j.phase }
            j.phase = "sent"; save(j, at)
        }
        if j.phase == "sent" {
            guard world.reseal() else { log("memory key: resealing did not finish; will try again"); return j.phase }
            j.phase = "resealed"; save(j, at)
            _ = world.replaceAtEdge()   // push what was resealed
        }
        guard j.phase == "resealed" else { return j.phase }
        guard let holders = world.holders() else { return j.phase }
        if !holders.isEmpty {
            guard let done = world.confirmed(j.new) else { return j.phase }
            let waiting = holders.filter { !done.contains($0) }
            guard waiting.isEmpty else {
                log("memory key: waiting for \(waiting.count) device(s) to move to the new key before the old one goes")
                return j.phase
            }
        }
        // A writer that had not noticed the change (a long-running Hermes)
        // may have sealed something under the old key since: once more.
        guard world.reseal() else { return j.phase }
        do { _ = try world.destroy(j.old) } catch {
            log("memory key: could not destroy the old key yet: \(error)")
            return j.phase
        }
        _ = world.announce(j.old)
        _ = world.replaceAtEdge()
        save(nil, at)
        log("memory key: the old key is destroyed; what it sealed can no longer be read anywhere")
        return "done"
    }

    /// The real world, for the app.
    static func live(keyring: ThreadKeyring, cloud: CloudLink) -> World {
        World(
            rotate: { try keyring.rotateMemoryKey() },
            destroy: { try keyring.destroyRetiredMemoryKey(fingerprint: $0) },
            replaceAtEdge: {
                let done = DispatchSemaphore(value: 0)
                nonisolated(unsafe) var ok = false
                DispatchQueue.main.async { MainActor.assumeIsolated { cloud.replaceMemoryKey { ok = $0; done.signal() } } }
                _ = done.wait(timeout: .now() + 120)
                return ok
            },
            holders: {
                let done = DispatchSemaphore(value: 0)
                nonisolated(unsafe) var out: [String]? = nil
                DispatchQueue.main.async { MainActor.assumeIsolated { cloud.memoryKeyHolders { out = $0; done.signal() } } }
                return done.wait(timeout: .now() + 60) == .success ? out : nil
            },
            reseal: { cli(["reseal-memory", "--json"])?["ok"] as? Bool == true },
            confirmed: { fp in
                guard let out = cli(["memory-epoch-status", "--json"]), out["ok"] as? Bool == true,
                      out["current"] as? String == fp else { return nil }
                let rows = out["machines"] as? [[String: Any]] ?? []
                return Set(rows.filter { $0["confirmed"] as? Bool == true }.compactMap { $0["device"] as? String })
            },
            announce: { cli(["memory-epoch-complete", $0, "--json"])?["ok"] as? Bool == true })
    }

    private static func cli(_ args: [String]) -> [String: Any]? {
        guard let python = MemoryReader.hermesPython(), let cli = MemoryReader.claimstoreCLI() else { return nil }
        let r = ScriptRunner.run(python, [cli] + args, timeout: 600)
        guard r.status == 0,
              let line = r.output.split(separator: "\n").last(where: { $0.hasPrefix("{") }) else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any]
    }
}
