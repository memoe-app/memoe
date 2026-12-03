import Foundation

/// Which recogniser's words a spoken turn went to the brain with.
///
/// ## Why this exists
///
/// On 2026-11-25 the owner compared a fresh free install with his own Mac and
/// said the free one sounded "very bad". His own Mac is on a paid plan and
/// reads turns in the cloud; the free one reads them on the device — and,
/// for the first twenty-odd seconds after every launch of a new build, not
/// even with the accurate model, but with the 160 ms streaming endpointer's
/// words, which are rougher by design. Nothing in `moe.log` said which of
/// those a turn had been read by: the cloud logged its own session, the
/// fallback logged one line, and the ordinary on-device read logged nothing
/// that named it. So "it sounded bad" could not be traced to an engine.
///
/// Every turn now ends in one line, `TurnEngine.logLine`, that names it.
/// The raw values are what that line prints; they name *roles*, never a
/// vendor's model, because the model behind a role changes and the role
/// does not.
public enum TurnEngine: String, Sendable, Equatable, CaseIterable {
    /// The paid plan's cloud recogniser, which heard the turn live.
    case cloud
    /// The accurate on-device model — the free path once it has loaded.
    case accurate
    /// The multilingual on-device model, for languages the accurate one was
    /// not trained on.
    case universal
    /// The streaming endpointer's live words, standing in: the accurate
    /// model was still loading, its read never came back, or it came back
    /// empty and unsure while the live words were not.
    case endpointerFallback = "endpointer-fallback"

    /// The one line every spoken turn ends in.
    ///
    /// `ms` is the read's own time: from asking the engine to having its
    /// words. Nil for the fallback, which is not a read — its words were
    /// already in hand when the turn was decided.
    public static func logLine(_ engine: TurnEngine, audioSeconds: Double, ms: Int?,
                               why: String? = nil) -> String {
        var line = String(format: "turn: read by %@ — %.1f s of audio", engine.rawValue, audioSeconds)
        if let ms { line += " in \(ms) ms" }
        if let why, !why.isEmpty { line += " (\(why))" }
        return line
    }

    /// Whether a turn may be given to the router for an accurate read.
    ///
    /// Before this, the answer was `accurateReady` alone — so a paid Mac's
    /// first turns after launch stood on the endpointer's words too, though
    /// the cloud recogniser had heard them live and needs nothing local to
    /// be loaded. The cloud is asked whenever it will read the turn; the
    /// local model only once it has loaded, because asking it cold holds
    /// the turn for the whole load.
    public static func mayReadAccurately(accurateReady: Bool, cloudReads: Bool) -> Bool {
        accurateReady || cloudReads
    }

    /// Whether a turn whose accurate model is still loading should wait for
    /// it rather than stand on the endpointer's words.
    ///
    /// Standing on them is right when there are some. When there are none it
    /// drops the turn with its audio never read, and an empty endpointer is
    /// not proof of silence: it returns nothing for some clips of clear
    /// speech. Four turns ended that way in October 2026. So with no live
    /// words, and audio louder than an empty room, the read is worth its
    /// wait (bounded by `TurnReadDeadline`).
    public static func shouldWaitForAccurate(live: String, level: Float) -> Bool {
        live.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !QuietTurnPolicy.isSilent(rms: level)
    }
}

/// The quiet line on the island while a turn is being heard by the
/// endpointer alone because the accurate model is still loading.
///
/// Text only, never spoken: it is not a reply and it is not an error. It
/// tells the person why the words on screen may be rougher than usual —
/// for the twenty-odd seconds it takes the accurate model to load after a
/// new build launches — and then it goes away by itself.
public enum HearingNote {
    public static let text = "Getting the accurate model ready…"

    /// The note, or nil when there is nothing to say: only while listening,
    /// and only when the turn would stand on the endpointer's words.
    public static func line(listening: Bool, accurateReady: Bool, cloudReads: Bool) -> String? {
        guard listening else { return nil }
        return TurnEngine.mayReadAccurately(accurateReady: accurateReady, cloudReads: cloudReads) ? nil : text
    }
}
