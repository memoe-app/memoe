import FluidAudio
import Foundation
import MoeComponents
import Testing
@testable import MoeMeeting

/// FluidAudio's revision marker on the diarizer folder (`DiarizerRevision`).
/// Without it the library refuses a Memoe-made folder offline and downloads
/// through it online — through a link, into a signed app.
struct DiarizerRevisionTests {

    let component = ComponentCatalog.speakerDiarization

    /// A root whose diarizer folder holds every manifest file at its size.
    private func root(complete: Bool = true) throws -> URL {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("moe-diar-\(UUID().uuidString)", isDirectory: true)
        let folder = root.appendingPathComponent(component.folder, isDirectory: true)
        for (i, file) in component.files.enumerated() where complete || i > 0 {
            let url = folder.appendingPathComponent(file.path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: url.path, contents: nil)
            let h = try FileHandle(forWritingTo: url)
            try h.truncate(atOffset: UInt64(file.bytes))
            try h.close()
        }
        return root
    }

    private func marker(_ root: URL) -> String? {
        try? String(contentsOf: root.appendingPathComponent(component.folder)
            .appendingPathComponent(DiarizerRevision.markerName), encoding: .utf8)
    }

    /// The linked library's pin is one Memoe has checked: if FluidAudio moves
    /// it, this goes red and `equivalent` has to be re-measured, never assumed.
    @Test func theLibrarysPinIsAKnownEquivalent() {
        #expect(DiarizerRevision.equivalent.contains(Repo.diarizer.revision))
    }

    /// …and Memoe's own component fetches that same commit.
    @Test func theComponentFetchesTheLibrarysPin() {
        #expect(component.base.absoluteString.contains(Repo.diarizer.revision))
    }

    @Test func aCompleteRealFolderIsVouchedForWithTheLibrarysPin() throws {
        let r = try root()
        defer { try? FileManager.default.removeItem(at: r) }
        #expect(DiarizerRevision.prepare(root: r) == .vouched)
        #expect(marker(r)?.trimmingCharacters(in: .whitespacesAndNewlines) == Repo.diarizer.revision)
        #expect(DiarizerRevision.prepare(root: r) == .nothingToDo)
    }

    @Test func anIncompleteFolderIsNot() throws {
        let r = try root(complete: false)
        defer { try? FileManager.default.removeItem(at: r) }
        if case .refused = DiarizerRevision.prepare(root: r) {} else { Issue.record("an incomplete folder was vouched for") }
        #expect(marker(r) == nil)
    }

    @Test func anUnknownPinIsNot() throws {
        let r = try root()
        defer { try? FileManager.default.removeItem(at: r) }
        if case .refused = DiarizerRevision.prepare(root: r, pin: "0123456789abcdef0123456789abcdef01234567") {} else {
            Issue.record("a pin nobody measured was vouched for")
        }
        #expect(marker(r) == nil)
    }

    /// Never written through a link — the app's bundle is behind it — and
    /// removed only when asked (`--fetch-models`).
    @Test func aLinkIsNeverWrittenThrough() throws {
        let fm = FileManager.default
        let target = try root()
        let r = fm.temporaryDirectory.appendingPathComponent("moe-diar-link-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: r, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: target); try? fm.removeItem(at: r) }
        let link = r.appendingPathComponent(component.folder)
        try fm.createSymbolicLink(at: link, withDestinationURL: target.appendingPathComponent(component.folder))

        if case .refused = DiarizerRevision.prepare(root: r) {} else { Issue.record("a link was written through") }
        #expect(marker(target) == nil)
        #expect(DiarizerRevision.prepare(root: r, unlinkLinks: true) == .unlinked)
        #expect((try? fm.destinationOfSymbolicLink(atPath: link.path)) == nil)
        #expect(fm.fileExists(atPath: target.appendingPathComponent(component.folder).path))
    }
}
