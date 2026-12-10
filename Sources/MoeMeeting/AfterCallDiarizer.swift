import FluidAudio
import Foundation
import MoeComponents

// The final grouping of voices, after the call: FluidAudio's offline
// pipeline (pyannote community-1 segmentation, WeSpeaker, PLDA, VBx) where it
// can run, and the online diarizer the meeting has always used where it
// cannot. docs/MEETING-ACCURACY.md, the after-call pass.
//
// Why both. The online diarizer (`FluidDiarizer`) joins any segment within a
// fixed cosine distance of a cluster, and on an eight-person call that merged
// people: two of its voices were each about half one person and half
// another. The offline pipeline clusters the whole recording at once and is
// FluidAudio's own best (about 12 % DER on its AMI subset, against about
// 30 % for the online one). But it is a new set of models that a Mac may not
// have yet, it needs macOS 15 in practice (FluidAudio documents an Apple BNNS
// crash on 14), and it is new code on the path that writes the notes — so
// anything short of a clean run falls back to exactly what a meeting did
// before, and says which one ran.

/// Whether the offline diarizer may run on this Mac now. A pure function of
/// what was observed, so every refusal can be tested.
public enum OfflineDiarization {

    public enum Readiness: Equatable, Sendable {
        case ready
        case unavailable(String)
    }

    /// - Parameters:
    ///   - osMajor: the running macOS major version.
    ///   - presence: the offline component on disk (sizes, not hashes;
    ///     the hashes were checked when it arrived).
    ///   - libraryPin: the diarizer commit the linked FluidAudio pins.
    ///   - componentPin: the commit Memoe fetched the component from.
    ///   - vouch: what `DiarizerRevision.prepare` made of the folder.
    public static func readiness(osMajor: Int, presence: ComponentFetcher.Presence,
                                 libraryPin: String, componentPin: String,
                                 vouch: DiarizerRevision.Outcome) -> Readiness {
        // FluidAudio's own warning: macOS 14 crashes in BNNS on this path,
        // and a crash here loses the meeting's notes, not just its names.
        guard osMajor >= 15 else { return .unavailable("needs macOS 15 or later") }
        guard presence == .present else { return .unavailable("its models are not on this Mac yet") }
        // A FluidAudio that pins another commit would find the revision
        // marker wrong and download whatever that commit holds into this
        // folder, unchecked. Refuse instead, and let the online one run.
        guard libraryPin == componentPin else {
            return .unavailable("FluidAudio pins diarizer \(libraryPin.prefix(8)), the models are \(componentPin.prefix(8))")
        }
        if case .refused(let why) = vouch { return .unavailable("revision not vouched: \(why)") }
        return .ready
    }

    /// The most voices worth asking for: everyone the call window listed, or
    /// else everyone the invite named, plus one — for the person who joined
    /// without being invited, or a voice that is two people's — or nil when
    /// neither is known. Never fewer than two: a call has another end.
    public static func speakerLimit(roster: Int?, invited: Int?) -> Int? {
        let known = (roster ?? 0) > 0 ? roster : ((invited ?? 0) > 0 ? invited : nil)
        guard let known else { return nil }
        return max(2, known + 1)
    }

    /// The people the call window listed, badges off and rejoins merged —
    /// what `speakerLimit` counts. Zero when there is no log.
    public static func rosterCount(_ log: SpeakerLightLog?) -> Int {
        guard let log else { return 0 }
        return Set(SpeakerLightMatch.people(log, invited: []).values.map(\.key)).count
    }
}

/// The offline pipeline as a `MeetingDiarizer`.
///
/// Its spans carry embeddings in the *online* diarizer's space, taken from
/// the same audio by `embedder`: the voice book holds fingerprints from that
/// model, and a fingerprint from another model compared against them would
/// be a number that means nothing. With no embedder the spans carry none,
/// and the voice book simply sits this meeting out.
public final class FluidOfflineDiarizer: MeetingDiarizer, @unchecked Sendable {
    private let lock = NSLock()
    private var models: OfflineDiarizerModels?
    private let root: URL
    private let embedder: FluidDiarizer?

    public init(root: URL = ComponentCatalog.modelsRoot, embedder: FluidDiarizer? = FluidDiarizer()) {
        self.root = root
        self.embedder = embedder
    }

    /// Ready to run now, or why not. Writes FluidAudio's revision marker
    /// when the folder is complete and the pin is the component's own.
    public func readiness() -> OfflineDiarization.Readiness {
        let component = ComponentCatalog.speakerDiarizationOffline
        let presence = ComponentFetcher.presence(of: component, in: root)
        let vouch = presence == .present
            ? DiarizerRevision.prepare(root: root, component: component)
            : .nothingToDo
        return OfflineDiarization.readiness(
            osMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
            presence: presence, libraryPin: Repo.diarizer.revision,
            componentPin: ComponentCatalog.offlineDiarizerRevision, vouch: vouch)
    }

    public func diarize(_ samples16k: [Float]) async throws -> [SpeakerSpan] {
        try await diarize(samples16k, maxSpeakers: nil)
    }

    public func diarize(_ samples16k: [Float], maxSpeakers: Int?) async throws -> [SpeakerSpan] {
        if case .unavailable(let why) = readiness() {
            throw AfterCallDiarizer.Unavailable(reason: why)
        }
        let models = try await load()
        var config = OfflineDiarizerConfig()
        config.clustering.maxSpeakers = maxSpeakers
        let manager = OfflineDiarizerManager(config: config)
        manager.initialize(models: models)
        let result = try await manager.process(audio: samples16k)
        var spans = result.segments.map {
            SpeakerSpan($0.speakerId, Double($0.startTimeSeconds), Double($0.endTimeSeconds))
        }
        if let embedder {
            // Best effort: a fingerprint that cannot be taken leaves that
            // span without one, never the meeting without its grouping.
            for i in spans.indices {
                spans[i].embedding = try? await embedder.embedding(
                    of: AfterCallDiarizer.slice(samples16k, spans[i].start, spans[i].end))
            }
        }
        return spans
    }

    private func load() async throws -> OfflineDiarizerModels {
        if let models = lock.withLock({ models }) { return models }
        // Only after `readiness`: the folder is complete, hash-checked when
        // it arrived, and carries the marker for the very commit the
        // library pins — so the loader finds it and downloads nothing.
        let loaded = try await OfflineDiarizerModels.load(
            from: ComponentCatalog.offlineDiarizerRoot(in: root))
        lock.withLock { models = loaded }
        return loaded
    }
}

/// The after-call grouping: the offline diarizer when it is ready and runs
/// clean, else the online one. Either way it says which one ran
/// (`lastNote`), for the log and the meeting's record.
public final class AfterCallDiarizer: MeetingDiarizer, @unchecked Sendable {

    /// The offline diarizer declined before doing anything.
    public struct Unavailable: Error, CustomStringConvertible {
        public var reason: String
        public var description: String { reason }
    }

    private let lock = NSLock()
    private let offline: MeetingDiarizer?
    private let online: MeetingDiarizer
    private var note: String?

    public init(offline: MeetingDiarizer?, online: MeetingDiarizer) {
        self.offline = offline
        self.online = online
    }

    /// What a meeting uses: the offline diarizer, its fingerprints taken by
    /// the same online diarizer that is its fallback (one model load).
    public static func standard() -> AfterCallDiarizer {
        let online = FluidDiarizer()
        return AfterCallDiarizer(offline: FluidOfflineDiarizer(embedder: online), online: online)
    }

    /// One line on the last run: which diarizer grouped the voices, and why
    /// the offline one did not when it did not.
    public var lastNote: String? { lock.withLock { note } }

    public func diarize(_ samples16k: [Float]) async throws -> [SpeakerSpan] {
        try await diarize(samples16k, maxSpeakers: nil)
    }

    public func diarize(_ samples16k: [Float], maxSpeakers: Int?) async throws -> [SpeakerSpan] {
        let limit = maxSpeakers.map { " (at most \($0) voices)" } ?? ""
        if let offline {
            let started = Date()
            do {
                let spans = try await offline.diarize(samples16k, maxSpeakers: maxSpeakers)
                // An empty answer over audio the caller already found speech
                // in is a failure in all but name.
                if !spans.isEmpty {
                    let took = String(format: "%.1f", Date().timeIntervalSince(started))
                    lock.withLock { note = "voices grouped after the call by the offline diarizer\(limit) in \(took) s" }
                    return spans
                }
                lock.withLock { note = "offline diarizer found no voices; the online one grouped them" }
            } catch is CancellationError {
                throw CancellationError()
            } catch let u as Unavailable {
                lock.withLock { note = "offline diarizer not used (\(u.reason)); the online one grouped the voices" }
            } catch {
                lock.withLock { note = "offline diarizer failed (\(error.localizedDescription)); the online one grouped the voices" }
            }
        } else {
            lock.withLock { note = "voices grouped by the online diarizer" }
        }
        return try await online.diarize(samples16k, maxSpeakers: maxSpeakers)
    }

    /// Up to ten seconds from the middle of a span: what the online
    /// embedding model reads in one window.
    static func slice(_ audio: [Float], _ start: Double, _ end: Double,
                      sampleRate: Double = meetingSampleRate, most: Double = 10) -> [Float] {
        let mid = (start + end) / 2
        let half = min(end - start, most) / 2
        let a = Swift.max(0, Swift.min(audio.count, Int((mid - half) * sampleRate)))
        let b = Swift.max(a, Swift.min(audio.count, Int((mid + half) * sampleRate)))
        return Array(audio[a..<b])
    }
}
