import Foundation

/// A meeting Memoe was killed in the middle of, finished the next time it
/// opens.
///
/// Such a meeting leaves two growing WAVs with unwritten headers, the
/// lines that had settled, and no record. It used to stay that way until
/// its owner happened to open it on the Meetings page and press **Write
/// the notes** — and even then the notes came from the live lines alone:
/// the voices were never told apart, nobody was named, the echo was never
/// removed, and the audio the setting promised to delete was never
/// deleted, because every one of those happens at `finish` and `finish`
/// never ran.
///
/// Meetily asks at launch and stitches checkpoints (MIT; the idea of doing
/// something at launch is theirs). Nothing needs asking here: the person
/// started that recording to get notes from it, the audio is whole up to
/// the moment of the crash, and the ordinary end of a meeting can simply
/// be run on it late.
public enum MeetingRecovery {

    /// Folders with audio or a transcript and no record, not touched for
    /// `quietFor` seconds (so a meeting being recorded right now, by this
    /// process or another, is never taken for a dead one). Newest first.
    public static func unfinished(in base: URL, quietFor: TimeInterval = 120, now: Date = Date()) -> [URL] {
        let fm = FileManager.default
        guard let folders = try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil) else { return [] }
        return folders.filter { folder in
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue,
                  !fm.fileExists(atPath: folder.appendingPathComponent("meeting.json").path),
                  // Tried once already and there was nothing to finish.
                  !fm.fileExists(atPath: folder.appendingPathComponent(triedMarker).path) else { return false }
            let parts = ["mic.wav", "system.wav", "transcript.txt"].map { folder.appendingPathComponent($0) }
            let dates = parts.compactMap { (try? fm.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date }
            guard let newest = dates.max(), now.timeIntervalSince(newest) >= quietFor else { return false }
            return frames(folder.appendingPathComponent("mic.wav")) > minimumFrames
                || frames(folder.appendingPathComponent("system.wav")) > minimumFrames
        }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }

    static let triedMarker = ".recovery-tried"

    /// Five seconds: less is a recording that never got going.
    static let minimumFrames = Int(meetingSampleRate) * 5

    /// Samples in a WAV this module was writing, from its size — the
    /// header's own count is zero until the file is closed.
    public static func frames(_ url: URL) -> Int {
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int) ?? 0
        return max(0, (size - Wav.headerBytes) / 2)
    }

    /// Write the sizes the close would have written, so the file opens as
    /// audio. Returns the frames it holds.
    @discardableResult
    public static func repairHeader(_ url: URL) -> Int {
        let n = frames(url)
        guard n > 0, let h = try? FileHandle(forUpdating: url) else { return 0 }
        defer { try? h.close() }
        try? h.seek(toOffset: 0)
        try? h.write(contentsOf: Wav.header(dataBytes: UInt32(n * 2)))
        return n
    }

    public static let cutOffNote = "Memoe quit while this meeting was being recorded. It was finished, and these notes written, the next time Memoe opened."

    /// Run the end of the meeting on what was left. Nil when there was
    /// nothing in the audio to finish, in which case the folder is as it
    /// was found.
    public static func finish(folder: URL, asr: MeetingAsr, diarizer: MeetingDiarizer?,
                              ownerVoice: MeetingOwnerVoice? = nil,
                              brain: MeetingBrain?, summarise: Bool, deleteRecordings: Bool,
                              youName: String? = nil, voiceBook: URL? = nil,
                              note: String = cutOffNote) async -> MeetingSummary.Outcome? {
        let fm = FileManager.default
        let mic = folder.appendingPathComponent("mic.wav"), system = folder.appendingPathComponent("system.wav")
        let count: [MeetingRecorder.Stream: Int] = [.mic: repairHeader(mic), .system: repairHeader(system)]
        guard (count[.mic] ?? 0) + (count[.system] ?? 0) > 0 else { return nil }

        // The lines that had settled are kept aside until the audio has
        // been read again, in case it cannot be.
        let live = folder.appendingPathComponent("transcript.txt")
        let aside = folder.appendingPathComponent("transcript-live.txt")
        try? fm.removeItem(at: aside)
        try? fm.moveItem(at: live, to: aside)

        let transcriber = MeetingTranscriber(folder: folder, asr: asr, diarizer: diarizer)
        transcriber.micWarmUpSeconds = 0
        transcriber.ownerVoice = ownerVoice
        let segments = await transcriber.finish(
            available: { count[$0] ?? 0 },
            url: { $0 == .mic ? mic : system })
        guard !segments.isEmpty else {
            try? fm.removeItem(at: live)
            try? fm.moveItem(at: aside, to: live)
            // Once is enough: it is not asked again at every launch.
            fm.createFile(atPath: folder.appendingPathComponent(triedMarker).path, contents: Data())
            return nil
        }
        try? fm.removeItem(at: aside)

        let seconds = Double(max(count[.mic] ?? 0, count[.system] ?? 0)) / meetingSampleRate
        let started = MeetingListing.recovered(folder: folder).startedAt
        return await MeetingSummary.write(
            folder: folder, segments: segments, startedAt: started, duration: seconds,
            drift: DriftReport(systemSeconds: Double(count[.system] ?? 0) / meetingSampleRate,
                               micSeconds: Double(count[.mic] ?? 0) / meetingSampleRate, wallSeconds: seconds),
            warnings: transcriber.warnings + [note],
            youName: youName, room: transcriber.room, oneVoice: transcriber.oneVoice,
            voiceprints: transcriber.voiceprints, voiceBook: voiceBook,
            brain: brain, summarise: summarise, deleteRecordings: deleteRecordings)
    }
}
