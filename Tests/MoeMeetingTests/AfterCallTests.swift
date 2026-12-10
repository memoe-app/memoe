import FluidAudio
import Foundation
import MoeComponents
import Testing
@testable import MoeMeeting

// The after-call pass (docs/MEETING-ACCURACY.md): the whole recording read
// again, the offline diarizer with the online one as its fallback, and the
// lights splitting a voice that is two people. Every guard here was
// reverted once and the suite watched going red; the revert is named on
// the test.

private func tok(_ word: String, _ start: Double, _ end: Double? = nil) -> TimedToken {
    TimedToken("▁" + word, start, end ?? start + 0.4)
}

// MARK: - The words, read again

struct AfterCallTextTests {

    /// Revert: keep every full-pass token (`out += sortedFull`) → red.
    @Test func fullPassWordsReplaceLiveOnesOnlyWhereTheLivePassHeardSpeech() {
        let live = [tok("hello", 10), tok("there", 10.5), tok("bye", 40)]
        let full = [tok("invented", 2), tok("hello", 10.1), tok("their", 10.6), tok("friend", 11),
                    tok("goodbye", 40.1), tok("invented", 70)]
        let m = AfterCallText.merge(live: live, full: full)
        #expect(m.tokens.map(\.token) == ["▁hello", "▁their", "▁friend", "▁goodbye"])
        #expect(m.replaced == 2 && m.kept == 0)
    }

    /// Revert: `minShare` to 0 *and* the `!inside.isEmpty` check (either one
    /// alone still holds) → a stretch the full pass heard nothing in loses
    /// its words. Red.
    @Test func aStretchTheFullPassSkippedKeepsItsLiveWords() {
        let live = [tok("one", 5), tok("two", 5.5), tok("three", 30)]
        let full = [tok("uno", 5.1), tok("dos", 5.6)]
        let m = AfterCallText.merge(live: live, full: full)
        #expect(m.tokens.map(\.token) == ["▁uno", "▁dos", "▁three"])
        #expect(m.replaced == 1 && m.kept == 1)
    }

    /// Revert: `minShare` to 0 → a full pass that dropped most of a
    /// sentence wins. Red.
    @Test func aFullPassWithFarFewerWordsForAStretchDoesNotWin() {
        let live = (0..<10).map { tok("w\($0)", 20 + Double($0) * 0.5) }
        let full = [tok("w0", 20.1), tok("w1", 20.6)]
        let m = AfterCallText.merge(live: live, full: full)
        #expect(m.tokens == live)
        #expect(m.kept == 1 && m.replaced == 0)
    }

    @Test func noLiveSpeechMeansNothingAtAll() {
        #expect(AfterCallText.merge(live: [], full: [tok("ghost", 3)]).tokens.isEmpty)
    }
}

// MARK: - The transcriber's end

struct AfterCallTranscriberTests {

    /// Live windows come back as "l…", the whole stream as "f…"; `failFull`
    /// makes the whole-stream read throw.
    struct TwoPass: MeetingAsr {
        var failFull = false
        func transcribeTimed(_ samples: [Float]) async throws -> [TimedToken] {
            let seconds = Double(samples.count) / meetingSampleRate
            let whole = seconds > 15
            if whole && failFull { throw CancellationError() }
            return (0..<max(Int(seconds), 1)).map {
                TimedToken("▁\(whole ? "f" : "l")\($0)", Double($0) + 0.1, Double($0) + 0.5)
            }
        }
    }

    private func meeting(_ asr: MeetingAsr, text: Bool = true) async throws -> (MeetingTranscriber, [Segment], URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("moe-ac-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let system = dir.appendingPathComponent("system.wav"), mic = dir.appendingPathComponent("mic.wav")
        let tests = MeetingTranscriberTests()
        try tests.wav(system, seconds: 20)
        try tests.wav(mic, seconds: 20, amplitude: 0.1)
        let t = MeetingTranscriber(folder: dir, asr: asr, diarizer: nil, windowSeconds: 10)
        t.afterCallText = text
        let frames: (MeetingRecorder.Stream) -> Int = { _ in 20 * 16_000 }
        let url: (MeetingRecorder.Stream) -> URL = { $0 == .system ? system : mic }
        while await t.tick(available: frames, url: url) {}
        let final = await t.finish(available: frames, url: url)
        return (t, final, dir)
    }

    /// Revert: comment out `if afterCallText { await reTranscribe(url: url) }`
    /// → the live words stay. Red.
    @Test func theWholeStreamsWordsReplaceTheLiveOnes() async throws {
        let (t, final, dir) = try await meeting(TwoPass())
        defer { try? FileManager.default.removeItem(at: dir) }
        let words = final.map(\.text).joined(separator: " ")
        #expect(words.contains("f1"))
        #expect(!words.contains("l1"))
        #expect(t.afterCallLines.contains { $0.contains("read again") })
        let onDisk = try String(contentsOf: t.transcriptURL, encoding: .utf8)
        #expect(onDisk.contains("f1"))
    }

    /// Revert: in `reTranscribe`, let `.failure` fall through to a merge
    /// with no full tokens and no live ones → the meeting loses its words. Red.
    @Test func aFailedWholeStreamReadKeepsTheLiveWords() async throws {
        let (t, final, dir) = try await meeting(TwoPass(failFull: true))
        defer { try? FileManager.default.removeItem(at: dir) }
        let words = final.map(\.text).joined(separator: " ")
        #expect(words.contains("l1"))
        #expect(!words.contains("f1"))
        #expect(t.afterCallLines.contains { $0.contains("failed") && $0.contains("live words kept") })
    }

    @Test func offIsTheLivePassExactly() async throws {
        let (t, final, dir) = try await meeting(TwoPass(), text: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(final.map(\.text).joined(separator: " ").contains("l1"))
        #expect(t.afterCallLines.isEmpty)
    }

    @Test func theAfterCallBoundScalesAndNeverGoesNegative() {
        #expect(MeetingTranscriber.afterCallSeconds(recorded: 0) == 25)
        #expect(MeetingTranscriber.afterCallSeconds(recorded: 3600) == 205)
        #expect(MeetingTranscriber.afterCallSeconds(recorded: -5) == 25)
        #expect(MeetingTranscriber.afterCallSeconds(recorded: .nan) == 25)
        // Both streams at their bound, plus diarization at three times its
        // measured rate, plus the summary's own 180 s ceiling, still fit the
        // meeting's budget: the notes never lose to the second look.
        // Revert: perRecordedSecond back to 0.1 → red.
        for d in [60.0, 1800, 2760, 3600, 7200] {
            let used = 2 * MeetingTranscriber.afterCallSeconds(recorded: d) + 0.1 * d + 180
            #expect(used < MeetingFinishBudget.seconds(recorded: d), "\(d) s recorded")
        }
    }
}

// MARK: - Which diarizer, and when

struct OfflineDiarizationTests {

    let pin = ComponentCatalog.offlineDiarizerRevision

    private func ready(os: Int = 26, presence: ComponentFetcher.Presence = .present,
                       library: String? = nil, vouch: DiarizerRevision.Outcome = .vouched) -> OfflineDiarization.Readiness {
        OfflineDiarization.readiness(osMajor: os, presence: presence, libraryPin: library ?? pin,
                                     componentPin: pin, vouch: vouch)
    }

    @Test func readyWhenEverythingHolds() {
        #expect(ready() == .ready)
        #expect(ready(vouch: .nothingToDo) == .ready)
    }

    /// Revert: the `osMajor >= 15` guard → red.
    @Test func macOS14IsRefused() {
        if case .unavailable(let why) = ready(os: 14) { #expect(why.contains("15")) } else { Issue.record("macOS 14 was let through") }
    }

    /// Revert: the presence guard → red.
    @Test func missingOrPartialModelsAreRefused() {
        for p in [ComponentFetcher.Presence.absent, .incomplete, .danglingLink] {
            if case .ready = ready(presence: p) { Issue.record("\(p) was let through") }
        }
    }

    /// A FluidAudio pinning another commit would download that commit into
    /// this folder, unchecked. Revert: the pin guard → red.
    @Test func aLibraryPinningAnotherCommitIsRefused() {
        if case .ready = ready(library: "0123456789abcdef0123456789abcdef01234567") {
            Issue.record("a foreign pin was let through")
        }
    }

    @Test func anUnvouchedFolderIsRefused() {
        if case .ready = ready(vouch: .refused("a link")) { Issue.record("an unvouched folder was let through") }
    }

    /// The pin the component fetches is the one the linked library pins today.
    @Test func theComponentPinIsTheLibrarys() {
        #expect(pin == Repo.diarizer.revision)
        #expect(DiarizerRevision.pinnedRevision(of: ComponentCatalog.speakerDiarizationOffline) == pin)
    }

    @Test func theSpeakerLimitIsTheRosterElseTheInvitePlusOne() {
        #expect(OfflineDiarization.speakerLimit(roster: 8, invited: 3) == 9)
        #expect(OfflineDiarization.speakerLimit(roster: 0, invited: 3) == 4)
        #expect(OfflineDiarization.speakerLimit(roster: nil, invited: 1) == 2)
        #expect(OfflineDiarization.speakerLimit(roster: nil, invited: nil) == nil)
        #expect(OfflineDiarization.speakerLimit(roster: 0, invited: 0) == nil)
    }

    @Test func theRosterCountsPeopleNotTiles() throws {
        let log = try #require(SpeakerLightLog.parse("""
            {"meta":{"v":1,"platform":"teams"}}
            {"participant":{"pid":"a1","name":"Person A","self":false}}
            {"participant":{"pid":"a2","name":"Person A Unverified","self":false}}
            {"participant":{"pid":"b","name":"Person B","self":false}}
            {"participant":{"pid":"s","name":"Screen share","self":false}}
            {"obs":{"tMs":0,"speaking":[]}}
            """))
        #expect(OfflineDiarization.rosterCount(log) == 2)
        #expect(OfflineDiarization.rosterCount(nil) == 0)
    }
}

struct AfterCallDiarizerTests {

    final class Fake: MeetingDiarizer, @unchecked Sendable {
        enum Mode { case spans([SpeakerSpan]), fail, unavailable }
        let mode: Mode
        var asked: Int??
        init(_ mode: Mode) { self.mode = mode }
        func diarize(_ samples: [Float]) async throws -> [SpeakerSpan] { try await diarize(samples, maxSpeakers: nil) }
        func diarize(_ samples: [Float], maxSpeakers: Int?) async throws -> [SpeakerSpan] {
            asked = .some(maxSpeakers)
            switch mode {
            case .spans(let s): return s
            case .fail: throw NSError(domain: "fake", code: 1)
            case .unavailable: throw AfterCallDiarizer.Unavailable(reason: "not here")
            }
        }
    }

    let offlineSpans = [SpeakerSpan("S1", 0, 5), SpeakerSpan("S2", 5, 9)]
    let onlineSpans = [SpeakerSpan("A", 0, 9)]

    @Test func theOfflineGroupingWinsWhenItRuns() async throws {
        let off = Fake(.spans(offlineSpans)), on = Fake(.spans(onlineSpans))
        let d = AfterCallDiarizer(offline: off, online: on)
        #expect(try await d.diarize([0], maxSpeakers: 5) == offlineSpans)
        #expect(off.asked == .some(5))
        #expect(on.asked == nil)
        #expect(d.lastNote?.contains("offline diarizer") == true)
    }

    /// Revert: rethrow from the generic `catch` instead of falling through
    /// → a failing offline run loses the meeting's speakers. Red.
    @Test func aFailureFallsBackToTheOnlineGrouping() async throws {
        let d = AfterCallDiarizer(offline: Fake(.fail), online: Fake(.spans(onlineSpans)))
        #expect(try await d.diarize([0], maxSpeakers: nil) == onlineSpans)
        #expect(d.lastNote?.contains("failed") == true)
    }

    @Test func modelsNotHereFallsBackAndSaysWhy() async throws {
        let d = AfterCallDiarizer(offline: Fake(.unavailable), online: Fake(.spans(onlineSpans)))
        #expect(try await d.diarize([0], maxSpeakers: nil) == onlineSpans)
        #expect(d.lastNote?.contains("not here") == true)
    }

    /// Revert: drop the `!spans.isEmpty` check → red.
    @Test func anEmptyOfflineAnswerFallsBack() async throws {
        let d = AfterCallDiarizer(offline: Fake(.spans([])), online: Fake(.spans(onlineSpans)))
        #expect(try await d.diarize([0], maxSpeakers: nil) == onlineSpans)
    }

    @Test func noOfflineDiarizerIsTheOnlineOne() async throws {
        let d = AfterCallDiarizer(offline: nil, online: Fake(.spans(onlineSpans)))
        #expect(try await d.diarize([0]) == onlineSpans)
    }

    /// The real offline diarizer, pointed at a root with no models, declines
    /// before touching FluidAudio — so it can never be what downloads them.
    @Test func theRealOfflineDiarizerDeclinesWithoutItsModels() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("moe-noff-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let off = FluidOfflineDiarizer(root: root, embedder: nil)
        if case .ready = off.readiness() { Issue.record("ready with no models") }
        await #expect(throws: AfterCallDiarizer.Unavailable.self) { try await off.diarize([0, 0]) }
        #expect(!FileManager.default.fileExists(atPath: root.path))
    }

    @Test func aFingerprintSliceIsAtMostTenSecondsFromTheMiddle() {
        let audio = [Float](repeating: 0, count: 60 * 16_000)
        #expect(AfterCallDiarizer.slice(audio, 10, 40).count == 10 * 16_000)
        #expect(AfterCallDiarizer.slice(audio, 10, 12).count == 2 * 16_000)
        #expect(AfterCallDiarizer.slice(audio, 58, 70).count <= 2 * 16_000 + 1)
    }
}

// MARK: - The offline component

struct OfflineComponentTests {

    let component = ComponentCatalog.speakerDiarizationOffline

    /// No build carries it, so it must not be among the components a slim
    /// build leaves out and a prepare build copies out of the app.
    @Test func itIsFetchOnlyAndNamed() {
        #expect(!ComponentCatalog.all.contains(component))
        #expect(ComponentCatalog.named("speaker-diarization-offline") == component)
        #expect(component.folder.hasPrefix(ComponentCatalog.offlineDiarizerRootName + "/"))
        // The folder FluidAudio's loader reads under the root it is given.
        #expect(component.folder.hasSuffix("/speaker-diarization"))
    }

    /// Every model FluidAudio's offline loader asks for is in the table.
    @Test func theTableCoversWhatTheLoaderNeeds() {
        let tops = Set(component.files.map { String($0.path.split(separator: "/")[0]) })
        for name in ["Segmentation.mlmodelc", "FBank.mlmodelc", "Embedding.mlmodelc", "PldaRho.mlmodelc",
                     "plda-parameters.json"] {
            #expect(tops.contains(name), "\(name) is not pinned")
        }
        #expect(component.files.allSatisfy { $0.sha256.count == 64 && $0.bytes > 0 })
        #expect(component.base.absoluteString.contains("/resolve/\(ComponentCatalog.offlineDiarizerRevision)/"))
    }

    /// The marker is written for the component's own pin. Revert the
    /// `pinnedRevision(of:) == pin` clause in `DiarizerRevision.prepare`
    /// → the moved component is refused. Red.
    @Test func itsFolderIsVouchedForWithItsOwnPin() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("moe-offv-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let folder = root.appendingPathComponent(component.folder, isDirectory: true)
        for file in component.files {
            let url = folder.appendingPathComponent(file.path)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            fm.createFile(atPath: url.path, contents: nil)
            let h = try FileHandle(forWritingTo: url)
            try h.truncate(atOffset: UInt64(file.bytes))
            try h.close()
        }
        // A pin that is neither measured-equivalent nor the component's own.
        if case .refused = DiarizerRevision.prepare(root: root, pin: "0123456789abcdef0123456789abcdef01234567",
                                                    component: component) {} else {
            Issue.record("a foreign pin was vouched for")
        }
        // The same files fetched from a commit nobody measured as equivalent
        // are vouched for under that commit and no other: the clause that
        // matters once the library's pin and `equivalent` part ways.
        let other = "89abcdef0123456789abcdef0123456789abcdef"
        let moved = Component(id: component.id, folder: component.folder, title: component.title,
                              without: component.without,
                              base: URL(string: "https://huggingface.co/x/y/resolve/\(other)/")!, files: component.files)
        #expect(!DiarizerRevision.equivalent.contains(other))
        #expect(DiarizerRevision.prepare(root: root, pin: other, component: moved) == .vouched)
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(DiarizerRevision.markerName))
        #expect(DiarizerRevision.prepare(root: root, pin: ComponentCatalog.offlineDiarizerRevision,
                                         component: component) == .vouched)
        let marker = try String(contentsOf: folder.appendingPathComponent(DiarizerRevision.markerName), encoding: .utf8)
        #expect(marker.trimmingCharacters(in: .whitespacesAndNewlines) == ComponentCatalog.offlineDiarizerRevision)
        // Ready, then, by the gate the diarizer itself asks.
        let off = FluidOfflineDiarizer(root: root, embedder: nil)
        #expect(off.readiness() == .ready)
    }
}
