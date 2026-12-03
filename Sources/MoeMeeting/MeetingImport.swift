import AVFoundation
import Foundation

/// A recording made somewhere else — a voice memo, a call saved by another
/// app — turned into a meeting: transcript, voices told apart, notes.
///
/// Meetily has it (`audio/import.rs`, MIT) and Memoe had no way in at all
/// for audio it did not record itself. It needs nothing new: the file is
/// decoded to the microphone's own format in a new meeting folder, and the
/// ordinary end of a meeting is run on it, exactly as for a meeting that a
/// crash cut off (`MeetingRecovery.finish`). One stream, so it is read as a
/// room: several voices on it are numbered, and one is left as it is.
public enum MeetingImport {

    public enum Failure: Error, Equatable {
        case unreadable(String)
        case empty
        public var sentence: String {
            switch self {
            case .unreadable(let why): return "Moe could not read that file as audio (\(why))."
            case .empty: return "There was no sound in that file."
            }
        }
    }

    /// What can be chosen.
    public static let extensions = ["m4a", "mp3", "wav", "aiff", "aif", "caf", "mp4", "mov", "m4v", "aac", "flac"]

    /// Decode `file` into a new meeting folder under `base` as `mic.wav`
    /// (16 kHz mono), a second at a time so an hour of audio is never in
    /// memory at once. The folder is dated by the file, so the meeting
    /// sorts where it happened.
    public static func prepare(_ file: URL, base: URL, now: Date = Date()) throws -> URL {
        let source: AVAudioFile
        do { source = try AVAudioFile(forReading: file) } catch {
            throw Failure.unreadable(error.localizedDescription)
        }
        let format = source.processingFormat
        guard source.length > 0 else { throw Failure.empty }
        // More than two channels: take the first. A multitrack file is not
        // something to average.
        guard let resampler = Resampler(from: format, channel: format.channelCount > 2 ? 0 : nil) else {
            throw Failure.unreadable("its format is not one Moe can convert")
        }
        let made = (try? file.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? now
        let folder = try MeetingRecorder.makeFolder(base: base, at: min(made, now))
        let out = folder.appendingPathComponent("mic.wav")
        FileManager.default.createFile(atPath: out.path, contents: Wav.header(dataBytes: 0),
                                       attributes: [.posixPermissions: 0o600])
        guard let handle = try? FileHandle(forWritingTo: out) else {
            try? FileManager.default.removeItem(at: folder)
            throw Failure.unreadable("the meeting folder could not be written")
        }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()

        let chunk = AVAudioFrameCount(max(1024, Int(format.sampleRate)))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else {
            try? FileManager.default.removeItem(at: folder)
            throw Failure.unreadable("out of memory")
        }
        var wrote = 0
        while source.framePosition < source.length {
            do { try source.read(into: buffer, frameCount: chunk) } catch { break }
            guard buffer.frameLength > 0, let converted = resampler.convert(buffer),
                  let data = converted.floatChannelData else { break }
            let samples = UnsafeBufferPointer(start: data[0], count: Int(converted.frameLength))
            Wav.pcm16(samples).withUnsafeBytes { try? handle.write(contentsOf: Data($0)) }
            wrote += samples.count
        }
        guard wrote > 0 else {
            try? FileManager.default.removeItem(at: folder)
            throw Failure.empty
        }
        // An empty call stream beside it, so the folder has the shape of
        // every meeting Memoe recorded and nothing downstream has to know.
        FileManager.default.createFile(atPath: folder.appendingPathComponent("system.wav").path,
                                       contents: Wav.header(dataBytes: 0),
                                       attributes: [.posixPermissions: 0o600])
        return folder
    }

    public static func note(_ file: URL) -> String {
        "Made from a recording you added (\(file.lastPathComponent)), not recorded by Memoe."
    }
}
