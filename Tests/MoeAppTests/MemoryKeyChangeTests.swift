import Foundation
import Testing
import CryptoKit
import MoeLedger
@testable import Moe

/// The memory-key change: never destroys before every device has moved,
/// resumes where it stopped, and a destroyed key never comes back.
@Suite(.serialized)
struct MemoryKeyChangeTests {
    final class Fake {
        var calls: [String] = []
        var edge = true, resealOK = true
        var holders: [String]? = []
        var confirmed: Set<String>? = []
        var destroyed: [String] = []
    }

    private func world(_ f: Fake) -> MemoryKeyChange.World {
        .init(rotate: { f.calls.append("rotate"); return ("old", "new") },
              destroy: { f.calls.append("destroy"); f.destroyed.append($0); return true },
              replaceAtEdge: { f.calls.append("edge"); return f.edge },
              holders: { f.holders }, reseal: { f.calls.append("reseal"); return f.resealOK },
              confirmed: { _ in f.confirmed }, announce: { f.calls.append("announce:\($0)"); return true })
    }

    private func paths() -> (URL, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mkc-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir.appendingPathComponent("j.json"), dir.appendingPathComponent("asked"))
    }

    @Test func nothingHappensUnlessAsked() {
        let f = Fake(); let (j, asked) = paths()
        #expect(MemoryKeyChange.step(world(f), at: j, asked: asked) == "" && f.calls.isEmpty)
    }

    @Test func withNoOtherDeviceItFinishesInOnePass() {
        let f = Fake(); let (j, asked) = paths()
        MemoryKeyChange.request(at: asked)
        #expect(MemoryKeyChange.step(world(f), at: j, asked: asked) == "done")
        #expect(f.calls == ["rotate", "edge", "reseal", "edge", "reseal", "destroy", "announce:old", "edge"])
        #expect(f.destroyed == ["old"] && MemoryKeyChange.load(j) == nil)
        #expect(!FileManager.default.fileExists(atPath: asked.path))
    }

    @Test func theOldKeyWaitsForAwayAndForAnAnswer() {
        let f = Fake(); let (j, asked) = paths()
        f.holders = ["machine-1"]; f.confirmed = []
        MemoryKeyChange.request(at: asked)
        #expect(MemoryKeyChange.step(world(f), at: j, asked: asked) == "resealed")
        f.holders = nil
        #expect(MemoryKeyChange.step(world(f), at: j, asked: asked) == "resealed")   // cannot tell: wait
        f.holders = ["machine-1"]; f.confirmed = nil
        #expect(MemoryKeyChange.step(world(f), at: j, asked: asked) == "resealed")
        #expect(f.destroyed.isEmpty && f.calls.filter { $0 == "rotate" }.count == 1)
        f.confirmed = ["machine-1"]
        #expect(MemoryKeyChange.step(world(f), at: j, asked: asked) == "done" && f.destroyed == ["old"])
    }

    @Test func aStepThatFailsIsTakenAgainNextTime() {
        let f = Fake(); let (j, asked) = paths()
        f.edge = false
        MemoryKeyChange.request(at: asked)
        #expect(MemoryKeyChange.step(world(f), at: j, asked: asked) == "minted")
        f.edge = true; f.resealOK = false
        #expect(MemoryKeyChange.step(world(f), at: j, asked: asked) == "sent")
        f.resealOK = true
        #expect(MemoryKeyChange.step(world(f), at: j, asked: asked) == "done")
        #expect(f.calls.filter { $0 == "rotate" }.count == 1)
    }

    /// The keyring itself: the change keeps the old key opening, the destroy
    /// removes it, and neither a destroyed nor a retired key is let back in.
    @Test func aDestroyedKeyNeverComesBack() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("kr-\(UUID().uuidString)")
        let ring = ThreadKeyring(url: dir.appendingPathComponent("thread-keys.json"))
        let first = try #require(try ring.memoryKey(peerBook: nil))
        let (old, new) = try ring.rotateMemoryKey()
        #expect(old == ThreadKeyring.fingerprint(first) && old != new)
        #expect(ring.openingKeys(for: ThreadKeyring.memoryKeyID).count == 2)
        #expect(ThreadKeyring.fingerprint(try #require(ring.key(for: ThreadKeyring.memoryKeyID))) == new, "after rotate")
        let raw = try String(contentsOf: dir.appendingPathComponent("thread-keys.json"), encoding: .utf8)
        #expect(raw.contains("superseded"))
        #expect(ring.refused.contains(old), "refused: \(ring.refused)")
        #expect(ThreadKeyring.fingerprint(first) == old)
        // A peer re-sending the old key does not make it current, smaller or not.
        _ = try ring.adopt(first, for: ThreadKeyring.memoryKeyID)
        #expect(ThreadKeyring.fingerprint(try #require(ring.key(for: ThreadKeyring.memoryKeyID))) == new)
        #expect(try ring.destroyRetiredMemoryKey(fingerprint: new) == false)     // never the current one
        #expect(try ring.destroyRetiredMemoryKey(fingerprint: old))
        #expect(ring.openingKeys(for: ThreadKeyring.memoryKeyID).count == 1 && ring.destroyed == [old])
        _ = try ring.adopt(first, for: ThreadKeyring.memoryKeyID)
        #expect(ring.openingKeys(for: ThreadKeyring.memoryKeyID).count == 1)
    }
}
