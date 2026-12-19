import CoreAudio
import Foundation
import MoeMeeting
import MoeVoice

/// Who else is on the microphone while Moe keeps voice processing set up.
///
/// Set up, voice processing holds the built-in microphone in its raw mode
/// for every app (`AudioFrontEnd.closeMain`). That is only allowed while
/// nobody else is listening, so this watches for anyone starting to: Core
/// Audio says so through a listener on each process, and a slow look every
/// few seconds stands behind the listeners in case one is missed.
///
/// What was already on the microphone when the watch began — the parts of
/// macOS that never leave it — is not an arrival, however often it stops
/// and starts.
@MainActor
final class MicNeighbours {
    /// Someone new is running input, or an app has started playing sound.
    /// Called once per watch, with which.
    var onArrival: ((Arrival) -> Void)?

    enum Arrival { case microphone, sound }

    private(set) var watching = false
    private var baseline: Set<AudioObjectID> = []
    /// Who was already playing sound when the watch began: kept for a
    /// shorter while for them (`MicProcessing.keepSeconds`), not let go.
    private var playingBaseline: Set<AudioObjectID> = []
    private var listened: Set<AudioObjectID> = []
    private var listeningToList = false
    private var listenedDevice: AudioObjectID?
    private var backstop: Task<Void, Never>?
    /// Where Core Audio delivers its notices. Never the main queue: Core
    /// Audio *waits* on the queue it is given, from the device's own I/O
    /// thread among others, and the main thread waits on Core Audio whenever
    /// it stops a reader or lets voice processing go. Given the main queue,
    /// the two waited on each other and `Moe --mic-probe` hung for good
    /// (sampled 2026-12-02: `HALObject::PropertiesChanged` in
    /// `dispatch_sync` against `RemovePropertyListener` on the main thread).
    /// The blocks here only hop.
    private static let notices = DispatchQueue(label: "moe.mic-neighbours")
    static let backstopSeconds: Double = 5

    /// Every other process running input now.
    static func others() -> [(objectID: AudioObjectID, pid: pid_t)] {
        let me = getpid()
        return ProcessList.runningInput().filter { $0.pid != me }
    }

    /// Where each of them lives, for `MicProcessing.mayKeepSetUp`.
    static func otherPaths() -> [String?] {
        others().map { ProcessList.path(forPID: $0.pid) }
    }

    /// Where every other process playing sound now lives, for
    /// `MicProcessing.mayKeepSetUp(playing:)`.
    static func otherPlayingPaths() -> [String?] {
        otherPlaying().map { ProcessList.path(forPID: $0.pid) }
    }

    static func otherPlaying() -> [(objectID: AudioObjectID, pid: pid_t)] {
        let me = getpid()
        return ProcessList.runningOutput().filter { $0.pid != me }
    }

    private static func defaultInput() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != kAudioObjectUnknown else { return nil }
        return device
    }

    func watch() {
        baseline = Set(Self.others().map(\.objectID))
        playingBaseline = Set(Self.otherPlaying().map(\.objectID))
        watching = true
        listen()
        backstop?.cancel()
        backstop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(Self.backstopSeconds * 1_000_000_000))
                guard !Task.isCancelled, let self, self.watching else { return }
                self.listen()
                self.check()
            }
        }
    }

    func unwatch() {
        watching = false
        backstop?.cancel(); backstop = nil
    }

    private func check() {
        guard watching else { return }
        // Sound first: it is what the person hears go quiet. Someone who
        // has started playing since the watch began — pressing play — gets
        // their sound back at once rather than after the hold.
        let started = Self.otherPlaying().filter { !playingBaseline.contains($0.objectID) }
        if MicProcessing.anyonePlaying(started.map { ProcessList.path(forPID: $0.pid) }) {
            unwatch()
            onArrival?(.sound)
            return
        }
        let now = Set(Self.others().map(\.objectID))
        guard !now.subtracting(baseline).isEmpty else { return }
        unwatch()
        onArrival?(.microphone)
    }

    /// A listener on the list of processes, and one on each process's
    /// "running input". Added once per process and left: Core Audio drops
    /// them with the process.
    private func listen() {
        if !listeningToList {
            var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            let status = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, Self.notices) { [weak self] _, _ in
                Task { @MainActor in
                    guard let self, self.watching else { return }
                    self.listen()
                    self.check()
                }
            }
            listeningToList = status == noErr
        }
        // The microphone itself. Its properties change when anyone starts
        // or stops reading it — five notices within 300 ms of a reader
        // starting, measured 2026-12-02 — whether or not that process was
        // known before, which the listeners below were seen to miss.
        if let device = Self.defaultInput(), device != listenedDevice {
            var address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertySelectorWildcard,
                                                     mScope: kAudioObjectPropertyScopeWildcard,
                                                     mElement: kAudioObjectPropertyElementWildcard)
            let status = AudioObjectAddPropertyListenerBlock(device, &address, Self.notices) { [weak self] _, _ in
                Task { @MainActor in self?.check() }
            }
            if status == noErr { listenedDevice = device }
        }
        let ids = ProcessList.processObjects()
        for id in ids where !listened.contains(id) {
            // Any scope: Core Audio sends this one in the input scope, and a
            // listener in the global scope is never called (measured
            // 2026-12-02, when an app opening the microphone went unnoticed).
            var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningInput,
                                                     mScope: kAudioObjectPropertyScopeWildcard,
                                                     mElement: kAudioObjectPropertyElementWildcard)
            let status = AudioObjectAddPropertyListenerBlock(id, &address, Self.notices) { [weak self] _, _ in
                Task { @MainActor in self?.check() }
            }
            // And its output: pressing play while voice processing is kept
            // must give the sound back at once, not at the backstop.
            var output = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningOutput,
                                                    mScope: kAudioObjectPropertyScopeWildcard,
                                                    mElement: kAudioObjectPropertyElementWildcard)
            _ = AudioObjectAddPropertyListenerBlock(id, &output, Self.notices) { [weak self] _, _ in
                Task { @MainActor in self?.check() }
            }
            if status == noErr { listened.insert(id) }
        }
        // An id Core Audio hands out again is a new process to listen to.
        listened.formIntersection(ids)
    }
}
