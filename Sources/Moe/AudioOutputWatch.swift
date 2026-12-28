import Combine
import CoreAudio
import Darwin
import Foundation

/// Whether another app on this Mac is playing sound — which is when macOS 27
/// may draw its Now Playing activity round a floating camera capsule
/// (`NotchGeometry.CapsuleCutout.nowPlaying`): album art left of the camera,
/// a waveform right of it, over every window, this app's included.
///
/// Why sound and not "now playing": the Now Playing state itself is not
/// readable. `MRMediaRemoteGetNowPlayingApplicationIsPlaying` answers false
/// and pid 0 to an unentitled process (measured 2026-12-26 with Spotify
/// playing), and the pill is not a window, so the window list never shows
/// it. What CoreAudio does report, with no permission and no device opened,
/// is which process is running output: `kAudioHardwarePropertyProcessObjectList`,
/// then each process object's `kAudioProcessPropertyIsRunningOutput`
/// (`pid 1018 com.spotify.client output=1` that day). Any sound counts —
/// a call, a video — so the island sometimes steps aside for a pill that
/// is not there. That costs a few points of room; the other way round
/// costs the owner's screenshot: the island's words under the system's pill.
///
/// Memoe's own sound never counts: not its own process (speech is played
/// in process), and not a process it launched (`afplay` and `say` in the
/// voice bench, the brain). Polled twice a second like `MicIndicatorWatch`,
/// because process objects come and go with the apps.
///
/// `playing` stays true for `linger` after the last other sound stops, so a
/// gap between tracks or a pause the system still shows does not slide the
/// island back under the pill and out again.
///
/// Only ever started on a Mac with a capsule (`NotchIsland.livePills`).
final class AudioOutputWatch: ObservableObject {
    static let shared = AudioOutputWatch()

    @Published private(set) var playing: Bool

    /// How long after the last sound stops the pill is still assumed to be
    /// on screen. Not measured: generous on purpose, as `MicIndicatorWatch`'s.
    static let linger: TimeInterval = 5

    private var lastPlaying: Date?
    private var timer: Timer?

    private init() {
        let now = Self.anotherAppPlaying()
        playing = now
        lastPlaying = now ? Date() : nil
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func poll() {
        let now = Date()
        if Self.anotherAppPlaying() { lastPlaying = now }
        let value = Self.holds(lastPlaying: lastPlaying, now: now)
        if value != playing { playing = value }
    }

    /// The rule, apart from the clock and the hardware.
    static func holds(lastPlaying: Date?, now: Date) -> Bool {
        guard let lastPlaying else { return false }
        return now.timeIntervalSince(lastPlaying) <= linger
    }

    /// One process CoreAudio knows about.
    struct Output: Equatable {
        let pid: pid_t
        /// Its parent, so a process Memoe launched is known as Memoe's.
        let parent: pid_t
        let running: Bool
    }

    /// Whether any of `outputs` is somebody else's sound: running, and
    /// neither `own` nor a process `own` launched.
    static func othersPlaying(_ outputs: [Output], own: pid_t) -> Bool {
        outputs.contains { $0.running && $0.pid != own && $0.parent != own && $0.pid > 0 }
    }

    static func anotherAppPlaying() -> Bool {
        othersPlaying(outputs(), own: getpid())
    }

    static func outputs() -> [Output] {
        processObjects().map { id in
            let pid: pid_t = property(id, kAudioProcessPropertyPID, -1)
            let running: UInt32 = property(id, kAudioProcessPropertyIsRunningOutput, 0)
            return Output(pid: pid, parent: parent(of: pid), running: running != 0)
        }
    }

    private static func processObjects() -> [AudioObjectID] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    private static func property<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                    _ fallback: T) -> T {
        var address = AudioObjectPropertyAddress(mSelector: selector,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var value = fallback
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : fallback
    }

    /// A process's parent, or -1 when it cannot be read (it has exited).
    private static func parent(of pid: pid_t) -> pid_t {
        guard pid > 0 else { return -1 }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? pid_t(info.pbi_ppid) : -1
    }
}
