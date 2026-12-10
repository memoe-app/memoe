import Foundation

/// The one meeting audio that outlives its summary is kept on purpose: a
/// short meeting whose transcript came out suspiciously thin keeps its WAVs as
/// evidence (`MeetingSummary.keepCeilingSeconds`). Each is bounded — 30
/// minutes, ~115 MB — but nothing bounded how many piled up. After
/// `maxAge` the evidence has had its chance to be looked at; the WAVs go, and
/// the record says so, the same way it does when the ceiling deletes them.
///
/// The other: a meeting that never got notes (summarising off, the AI
/// unavailable, Moe quit mid-meeting, the notes could not be written) keeps
/// its audio, because it is what the notes can be written from again. That
/// used to be forever — recordings of other people, with no limit at all
/// (docs/HIPAA.md). It now has the same 30 days, unless the person chose to
/// keep their audio ("Keep the audio after the notes are written" on the
/// Meetings page): then nothing here touches it.
///
/// Nothing else in the folder (the transcript, the notes, the record) is
/// touched.
public enum MeetingAudioJanitor {
    public static let maxAge: TimeInterval = 30 * 24 * 3600
    public static let wavs = ["system.wav", "mic.wav"]

    public static let deletedNote =
        "The recording was kept for 30 days because the transcript looked incomplete, then removed."
    public static let unsummarisedNote =
        "The recording was kept for 30 days so the notes could be written from it, then removed."

    /// Delete a meeting's audio. True only when none of it is left on disk.
    static func removeAudio(in folder: URL) -> Bool {
        let fm = FileManager.default
        let urls = wavs.map { folder.appendingPathComponent($0) }
        for url in urls { try? fm.removeItem(at: url) }
        return urls.allSatisfy { !fm.fileExists(atPath: $0.path) }
    }

    /// Which note a meeting's audio would be removed under, or nil when it
    /// stays. `audioKeptByChoice`: the person turned on keeping the audio.
    static func reason(for record: MeetingRecord, now: Date, audioKeptByChoice: Bool) -> String? {
        guard !record.recordingsDeleted, now.timeIntervalSince(record.startedAt) > maxAge else { return nil }
        // Kept as evidence of a thin transcript: goes whatever the setting,
        // because it was only kept against the setting in the first place.
        if record.summarised, record.recordingsKeptReason != nil { return deletedNote }
        // No notes on disk: the audio was kept to write them from.
        if !record.summarised || record.summaryFile == nil {
            return audioKeptByChoice ? nil : unsummarisedNote
        }
        return nil
    }

    /// Folder names whose kept audio was removed. `audioKeptByChoice` is the
    /// person's "Keep the audio after the notes are written"; there is no
    /// default, so a caller that never read the setting cannot delete what
    /// the person asked to keep.
    @discardableResult
    public static func sweep(meetings: URL, now: Date = Date(), audioKeptByChoice: Bool) -> [String] {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: meetings, includingPropertiesForKeys: nil) else {
            return []
        }
        var swept: [String] = []
        for folder in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let recordURL = folder.appendingPathComponent("meeting.json")
            guard var record = try? MeetingRecord.load(recordURL),
                  let note = reason(for: record, now: now, audioKeptByChoice: audioKeptByChoice)
            else { continue }
            let present = wavs.map { folder.appendingPathComponent($0) }
                .filter { fm.fileExists(atPath: $0.path) }
            guard !present.isEmpty else { continue }
            // Still there: the record keeps saying so, and it is tried again.
            guard removeAudio(in: folder) else { continue }
            record.recordingsKeptReason = nil
            record.recordingsDeleted = true
            record.recordingsDeletedNote = note
            if let data = try? record.json() {
                try? data.write(to: recordURL)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: recordURL.path)
            }
            swept.append(folder.lastPathComponent)
        }
        return swept
    }
}
