import FluidAudio
import Foundation
import Testing
@testable import Moe

/// The accurate on-device model is Parakeet Ultra, with v3 behind it
/// (`AccurateModel`), and the app's model tables agree with that. Each test
/// here is one way the upgrade could quietly not happen, or happen and
/// leave a turn with nothing to read it.
struct AccurateModelTests {

    @Test func ultraIsTheAccurateModelAndV3ItsFallback() {
        #expect(AccurateModel.preferred == .ultra)
        #expect(AccurateModel.earlier == .v3)
    }

    @Test func withUltraOnDiskUltraLoadsFirstAndV3StandsBehindIt() {
        let plan = AccurateModel.plan(preferredPresent: true, earlierPresent: true)
        #expect(plan.order == [.ultra, .v3])
        #expect(!plan.fetchPreferredLater)
        #expect(AccurateModel.plan(preferredPresent: true, earlierPresent: false).order == [.ultra, .v3])
    }

    /// An install from before Ultra: the first turn must not wait for a
    /// 600 MB download when a model it can use is already here.
    @Test func withOnlyV3OnDiskV3LoadsNowAndUltraIsFetchedForLater() {
        let plan = AccurateModel.plan(preferredPresent: false, earlierPresent: true)
        #expect(plan.order == [.v3, .ultra])
        #expect(plan.fetchPreferredLater)
    }

    /// Nothing on disk: a download either way, the better one first, and a
    /// second model to try rather than silence when the first will not come.
    @Test func withNothingOnDiskBothAreTriedUltraFirst() {
        let plan = AccurateModel.plan(preferredPresent: false, earlierPresent: false)
        #expect(plan.order == [.ultra, .v3])
        #expect(!plan.fetchPreferredLater)
    }

    /// The bundle carries the folder FluidAudio looks in for Ultra — named
    /// by the library, not by this test — and not v3's, which is retired so
    /// a link an earlier release left is cleared rather than left dangling.
    @Test func theBundleCarriesUltraWhereFluidAudioLooksForIt() {
        let ultraFolder = AsrModels.defaultCacheDirectory(for: AccurateModel.preferred).lastPathComponent
        let v3Folder = AsrModels.defaultCacheDirectory(for: AccurateModel.earlier).lastPathComponent
        #expect(Models.bundled.contains { $0.name == ultraFolder })
        #expect(!Models.bundled.contains { $0.name == v3Folder })
        #expect(Models.retired.contains { $0.name == v3Folder })
    }

    /// Sparkle replaces the app in place, so the v3 link the last release
    /// made now points at nothing. It must go, and Ultra be linked.
    @Test func anUpdateClearsTheV3LinkAndLinksUltra() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("moe-ultra-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        let ultraFolder = AsrModels.defaultCacheDirectory(for: AccurateModel.preferred).lastPathComponent
        let v3Folder = AsrModels.defaultCacheDirectory(for: AccurateModel.earlier).lastPathComponent
        let bundle = base.appendingPathComponent("New.app/Models", isDirectory: true)
        let carried = bundle.appendingPathComponent(ultraFolder, isDirectory: true)
        try fm.createDirectory(at: carried, withIntermediateDirectories: true)
        try Data("weights".utf8).write(to: carried.appendingPathComponent("model.bin"))
        let roots = base.appendingPathComponent("roots", isDirectory: true)
        let cache = Models.Root.appSupport.url(under: roots)
        try fm.createDirectory(at: cache, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: cache.appendingPathComponent(v3Folder),
                                  withDestinationURL: URL(fileURLWithPath: "/nonexistent/Old.app/Models/\(v3Folder)"))

        let said = Models.linkIfNeeded(rootsUnder: roots, models: bundle)

        #expect((try? fm.destinationOfSymbolicLink(atPath: cache.appendingPathComponent(v3Folder).path)) == nil)
        #expect((try? fm.destinationOfSymbolicLink(atPath: cache.appendingPathComponent(ultraFolder).path)) == carried.path)
        #expect(said.contains("cleared 1 stale"))
    }

    /// A v3 that was downloaded (a real folder) is somebody's model and the
    /// fallback: never removed.
    @Test func aDownloadedV3IsKept() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("moe-ultra-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: base) }
        let v3Folder = AsrModels.defaultCacheDirectory(for: AccurateModel.earlier).lastPathComponent
        let bundle = base.appendingPathComponent("New.app/Models", isDirectory: true)
        try fm.createDirectory(at: bundle, withIntermediateDirectories: true)
        let roots = base.appendingPathComponent("roots", isDirectory: true)
        let real = Models.Root.appSupport.url(under: roots).appendingPathComponent(v3Folder, isDirectory: true)
        try fm.createDirectory(at: real, withIntermediateDirectories: true)
        try Data("v3".utf8).write(to: real.appendingPathComponent("model.bin"))

        _ = Models.linkIfNeeded(rootsUnder: roots, models: bundle)

        #expect((try? Data(contentsOf: real.appendingPathComponent("model.bin"))) == Data("v3".utf8))
    }
}
