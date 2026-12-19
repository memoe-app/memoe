import AVFoundation
import CoreAudio
import Foundation
import MoeIsland
import MoeVoice
import MoeMeeting
import MoeObjC
import Synchronization

/// The one audio graph: microphone in, Moe's voice out, echo cancellation
/// between them. VOICE-PLAN.md §3.
///
/// Built once and kept up for as long as anything might need it. The old
/// engine built and tore this down around every turn, which is where the
/// engine restarts in front of slow turns, the -10875 format errors and the
/// "cut off mid-sentence" bugs all came from.
///
/// Voice processing (Apple's echo canceller) is enabled on *both* nodes,
/// as `AudioGate` proved and `MicCapture` already does, and the ducking of
/// every other app's audio that comes with it is switched off. Everything
/// Moe says goes out through this graph, so the canceller has Moe's voice
/// as its reference and the microphone does not hear it.
///
/// That graph runs only for a turn, or while Moe's voice plays
/// (`MicProcessing`). Between turns it is let go altogether (`closeMain`),
/// and when the microphone must stay open anyway (the wake word's
/// standby, the minute kept after a turn, Settings recording a sample) a
/// second, plain engine holds it instead. A running voice-processing unit
/// puts the built-in microphone into its processed mode for every app on
/// the Mac, so an idle Moe must not run one.
///
/// The render thread does one thing: copy channel 0 into a ring buffer and
/// signal. No allocation, no actor hop, no lock. A dedicated task drains
/// the ring and feeds `AudioPipeline`, which owns everything downstream.
@MainActor
final class AudioFrontEnd {

    enum Cue { case wake, close }

    // MARK: - Configuration

    /// Apple's voice processing on the graph, as wanted. Default on: every
    /// open-mic mode needs it, and the ducking it used to cost is disabled
    /// below. What actually runs is `echoCancellationActive`: never while
    /// a call app holds the microphone (see `MicHolders`) — voice
    /// processing flips the built-in microphone into its raw multi-channel
    /// mode for every process and the call's far end stops hearing the
    /// user. Checked at start and every `callCheckSeconds` while the graph
    /// is up; the graph restarts to change it, and `onRestarted` says so.
    var echoCancellation = true
    private(set) var echoCancellationActive = false
    /// The call app the microphone was left plain for.
    private(set) var echoCancellationHeldBy: String?
    /// The live check, replaceable for tests.
    var callAppsOnMicrophone: () -> [CallMicDebounce.Holder] = {
        CallApps.holdingMicrophone().map { .init(name: $0.name, isBrowser: $0.kind == .browser) }
    }
    var callCheckSeconds: Double = 2
    private var callWatch: Task<Void, Never>?
    /// Whether Moe has audio queued or playing — a restart stops the player,
    /// so only a dedicated call app may take the microphone mid-sentence.
    /// Set by `VoiceEngine`.
    var playbackBusy: () -> Bool = { false }
    /// The call the watchdog has decided owns the microphone, if any. Set
    /// through `CallMicDebounce` (and at once for a dedicated call app), so
    /// a browser's two-second grab never reaches the graph (ticket #12).
    private var callHolding: String?
    private var callDebounce = CallMicDebounce()
    private let callClock: () -> Double = { ProcessInfo.processInfo.systemUptime }
    /// Voice processing came on or went off (the graph restarted for it).
    var onEchoCancellationChanged: ((Bool) -> Void)?

    // MARK: - Outputs (main actor)

    /// One scheduled buffer has been played out: its length in frames and
    /// the tag it was scheduled with, so a completion that belongs to a
    /// playback already stopped can be told apart from the current one.
    var onBufferHeard: ((_ frames: Int, _ tag: Int) -> Void)?
    var onError: ((String) -> Void)?
    /// The device changed under a running graph (headphones, AirPods, a
    /// display with audio). The graph was restarted if it was wanted.
    var onRestarted: (() -> Void)?
    /// The player lost what it had queued (device change): no completion
    /// will ever come for those buffers.
    var onPlaybackLost: (() -> Void)?
    /// The microphone stopped working (`dead` true, with what to tell the
    /// person) or came back (`dead` false). Said on the change only, never
    /// once per failed try: a status, not an error per attempt.
    var onMicrophoneHealth: ((_ dead: Bool, _ message: String?) -> Void)?
    /// Every restart failed, or the graph runs and delivers nothing.
    private(set) var microphoneDead = false

    // MARK: - Graph

    /// Replaced, never retried, when it can no longer be trusted
    /// (`MicEngineRenewal`): an engine whose input node went stale stays
    /// stale for as long as it lives.
    private var engine = AVAudioEngine()
    /// The last `start()` on this engine threw.
    private var lastStartFailed = false
    private let player = AVAudioPlayerNode()
    /// Moe's speaking speed, between the voice and the mixer: faster without
    /// a higher pitch, applied as the audio plays, so a reply still being
    /// spoken changes speed within a buffer (`setSpeakingSpeed`).
    private let speed = AVAudioUnitTimePitch()
    /// The speed last asked for, put back on `speed` whenever the engine is
    /// renewed, so a new engine never quietly speaks at 1×.
    private var speakingRate: Float = 1
    private let cuePlayer = AVAudioPlayerNode()
    private var playbackFormat: AVAudioFormat
    private var cueFormat: AVAudioFormat
    /// The main engine — voice processing and playback — is running.
    private(set) var isRunning = false
    /// The main engine is set up (tap installed, nodes connected, prepared).
    /// Only on the way to running: it is never kept set up while idle
    /// (`closeMain`).
    private var mainConfigured = false
    /// Voice processing has been asked of `engine` since it was built, so a
    /// unit may exist in it, running or not, and the microphone may be in
    /// its raw mode. Only `renewEngine` clears it. Kept here because asking
    /// a never-used engine creates its input node.
    private var voiceProcessingSetUp = false
    /// The plain microphone, for when the microphone must be open but no
    /// turn needs voice processing. Input only; never has voice processing,
    /// so it never goes stale the way a toggled engine does.
    private var plainEngine = AVAudioEngine()
    private(set) var plainRunning = false
    private var plainObserver: NSObjectProtocol?
    /// Hears a turn's first words while voice processing is being set up.
    private var bridge: BridgeMic?
    /// A turn's voice processing being set up off the main thread
    /// (`beginSetUp`). The bridge is hearing the turn meanwhile.
    private final class SetUp: @unchecked Sendable {
        let id: Int
        let askedAt: Double
        let done = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var failure: Error?
        init(id: Int, askedAt: Double) { self.id = id; self.askedAt = askedAt }
        func fail(_ error: Error) { lock.lock(); failure = error; lock.unlock() }
        var error: Error? { lock.lock(); defer { lock.unlock() }; return failure }
    }
    private var settingUp: SetUp?
    private var setUpCount = 0
    /// A cue asked for while that was under way; played once it is done.
    private var pendingCue: Cue?
    private static let setUpQueue = DispatchQueue(label: "moe.audio-setup", qos: .userInteractive)
    /// Voice processing may stay set up between turns while nobody else is
    /// on the microphone (`MicProcessing.mayKeepSetUp`). Off, it is let go
    /// after every turn.
    var keepsVoiceProcessingSetUp = true
    /// Where the program of every other process on the microphone is.
    /// Replaceable for tests.
    var othersOnMicrophone: () -> [String?] = { MicNeighbours.otherPaths() }
    /// Who else is playing sound, replaceable for tests: while anyone is,
    /// voice processing is kept only briefly, because kept it turns them
    /// down (`MicProcessing.keepForSecondsWhilePlaying`).
    var othersPlayingSound: () -> [String?] = { MicNeighbours.otherPlayingPaths() }
    /// Watches for anyone arriving while it is kept.
    private let neighbours = MicNeighbours()
    /// The devices it was kept on; on any others it is of no use.
    private var keptDevices: [AudioDeviceID] = []
    /// Which keeping this is, so the let-go timer of an earlier one (a turn
    /// came and went in between) does nothing (`MicProcessing.keepForSeconds`).
    private var keptGeneration = 0
    /// Set up and stopped: the microphone is in its raw mode for the next
    /// turn's sake, and `neighbours` is watching. For the probe too.
    var voiceProcessingKept: Bool { voiceProcessingSetUp && mainConfigured && !isRunning }
    /// A turn (or a key press about to open one) wants voice processing.
    /// Set by `VoiceEngine` from the voice state (`needsCanceller`).
    private(set) var turn = false
    /// The wait before an ended turn gives the microphone back plain.
    private var release: Task<Void, Never>?
    /// What the microphone is now, for the log and the `--mic-probe`.
    var source: MicProcessing.Source {
        isRunning ? (echoCancellationActive ? .processed : .plain) : (plainRunning ? .plain : .none)
    }
    /// Either engine is delivering the microphone.
    var graphUp: Bool { isRunning || plainRunning || settingUp != nil }
    /// How long the last switch to voice processing took, from the ask to
    /// its first buffer; for the log and the probe.
    var lastProcessedReadyMs: Double?
    /// For the probe: samples ever written to the ring, and at what rate.
    var ringWritten: Int { ring.samplesWritten }
    var ringRate: Double { ring.rate }
    /// For the probe: a count it can read off the main thread, which
    /// setting voice processing up blocks.
    var ringCounter: @Sendable () -> Int {
        let ring = self.ring
        return { ring.samplesWritten }
    }
    /// For the probe: the channels the open input node reads, nil if none.
    var inputChannels: Int? {
        isRunning ? Int(engine.inputNode.outputFormat(forBus: 0).channelCount)
            : plainRunning ? Int(plainEngine.inputNode.outputFormat(forBus: 0).channelCount) : nil
    }
    /// `start()` was asked for and `stop()` has not been: what to restore
    /// after the device changes under us.
    private var wantedUp = false
    private var teardown: Task<Void, Never>?
    /// A turn ended with nothing left listening, so the microphone was closed
    /// rather than reopened plain (`demote`); also true for the moment between
    /// the processed engine going and the plain one opening. Only a start, a
    /// turn, Moe's voice or `demote` itself may open the microphone again —
    /// not a device change. Cleared by `bringUp` and `stop`, not `takeDown`:
    /// one device change can arrive as several notifications.
    private(set) var resting = false
    /// The run bringing the graph back after it failed to start; nil when
    /// none is under way.
    private var recovery: Task<Void, Never>?
    /// This device would not start with voice processing, so the graph runs
    /// plain on it — no echo cancellation — until the configuration changes.
    /// Kept across restarts so nothing retries what was just refused.
    private var voiceProcessingRefused = false
    /// Notices a running graph that delivers nothing (`CaptureWatchdog`).
    private var captureWatchdog = CaptureWatchdog()
    private var captureWatch: Task<Void, Never>?
    private var configObserver: NSObjectProtocol?
    /// The device belongs to someone else (a meeting); buffers arrive
    /// through `feedExternalInput` instead.
    private(set) var externalInput = false

    // MARK: - Capture path

    private let ring: SampleRing
    private let pipeline: AudioPipeline
    private let signal: AsyncStream<Void>
    private let wake: AsyncStream<Void>.Continuation
    private var drain: Task<Void, Never>?

    init(pipeline: AudioPipeline, playbackRate: Double = 24_000) {
        self.pipeline = pipeline
        self.ring = SampleRing(capacity: 48_000 * 4)
        self.playbackFormat = AVAudioFormat(standardFormatWithSampleRate: playbackRate, channels: 1)!
        self.cueFormat = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let (stream, cont) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        self.signal = stream
        self.wake = cont
        engine.attach(player)
        engine.attach(speed)
        engine.attach(cuePlayer)
        neighbours.onArrival = { [weak self] in self?.letGoKept($0) }
        startDrain()
        observeConfiguration()
        observePlainConfiguration()
        listenForDefaultDeviceChanges()
    }

    /// The device changed under us: AirPods on, headphones out, a display
    /// with speakers. The engine stops itself and the tap goes dead — Moe
    /// would look alive and hear nothing, and the next `play()` would throw.
    /// Bring it back if it was wanted. Per engine: a new one is observed
    /// afresh.
    ///
    /// No queue: the engine posts this from its own queue and waits for the
    /// observer. Handed to the main queue, it waited for the main thread —
    /// and the main thread, letting an engine go, waits for the engine's
    /// queue. `Moe --mic-probe` hung there on 2026-12-02 (sampled:
    /// `-[AVAudioEngine dealloc]` against `IOUnitConfigurationChanged`).
    /// The observer only hops, so the engine's queue never waits.
    private func observeConfiguration() {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in self?.deviceChanged() }
        }
    }

    private func observePlainConfiguration() {
        if let plainObserver { NotificationCenter.default.removeObserver(plainObserver) }
        plainObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: plainEngine, queue: nil
        ) { [weak self] _ in
            Task { @MainActor in
                // Only a running plain engine is ours to react to; a stopped
                // one is re-read when it next starts.
                guard let self, self.plainRunning else { return }
                self.deviceChanged()
            }
        }
    }

    /// Throw the engine away and build another, with the same two players.
    /// Only while the graph is down. A new engine starts with voice
    /// processing off and reads the device as it is now.
    private func renewEngine(_ why: MicEngineRenewal.Reason) {
        Log.write("audio: a new audio engine — \(why)")
        let old = engine
        old.stop()
        // Off before it is dropped, so the microphone is given back now and
        // not whenever the last reference goes. In place leaves *this*
        // engine's input stale (`MicEngineRenewal`), and it is never used
        // again.
        if voiceProcessingSetUp {
            try? MoeObjC.catchException {
                try? old.inputNode.setVoiceProcessingEnabled(false)
            }
        }
        old.detach(player)
        old.detach(speed)
        old.detach(cuePlayer)
        engine = AVAudioEngine()
        engine.attach(player)
        engine.attach(speed)
        engine.attach(cuePlayer)
        // The same unit, moved: its rate is put back rather than trusted
        // to have survived the detach.
        speed.rate = speakingRate
        lastStartFailed = false
        mainConfigured = false
        voiceProcessingSetUp = false
        isRunning = false
        observeConfiguration()
    }

    /// The plain engine, thrown away and built again (a new device, or its
    /// input read stale).
    private func renewPlainEngine() {
        stopPlain()
        plainEngine = AVAudioEngine()
        observePlainConfiguration()
    }

    /// Record the microphone's health and say so on a change.
    func noteMicrophone(dead: Bool, message: String? = nil) {
        guard dead != microphoneDead else { return }
        microphoneDead = dead
        Log.write(dead ? "audio: microphone marked not working" : "audio: microphone working again")
        onMicrophoneHealth?(dead, message)
    }

    static let deadMessage = "Moe can't hear you — the microphone won't start. Moe will try it again the next time you talk to it."
    static let silentMessage = "Moe can't hear you — the microphone is on but sending nothing. Reconnecting it, or quitting and reopening Memoe, should bring it back."

    private func deviceChanged() {
        Log.write("audio: device configuration changed")
        let wanted = wantedUp
        let idleFuse = teardown != nil
        let wasResting = resting
        // Whatever was queued on the player is gone with the device; the
        // pump must not wait for its completions. Both engines come down:
        // the plain one reads the device too.
        takeDown()
        // Is this a different device, or the same one reconfigured — which
        // is what our own restarts can look like from here (switching voice
        // processing re-shapes the unit)? Only a different device earns a
        // clean slate. Otherwise a restart that announced itself would
        // forget what was just refused and what the watchdog had already
        // tried, and the bounded things here would stop being bounded.
        let devices = Self.defaultDevices()
        let different = devices != knownDevices
        knownDevices = devices
        if different {
            // It may take the voice processing the last one refused…
            voiceProcessingRefused = false
            // …and is a new thing for the watchdog to judge.
            captureWatchdog = CaptureWatchdog()
            renewPlainEngine()
        }
        // Closed because nothing is listening: the next start sets it up.
        guard wanted, !wasResting, !externalInput else { return }
        // A run already bringing the graph back on these same devices is
        // left to finish its ladder rather than sent back to the first rung.
        if recovery != nil, !different, !graphUp { return }
        recover(idleFuse: idleFuse)
    }

    /// The default input and output devices, as Core Audio names them now.
    private var knownDevices: [AudioDeviceID] = []
    private static func defaultDevices() -> [AudioDeviceID] {
        [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice].map { selector in
            var address = AudioObjectPropertyAddress(mSelector: selector,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            var device = AudioDeviceID(0)
            var size = UInt32(MemoryLayout<AudioDeviceID>.size)
            AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
            return device
        }
    }

    static func shape(_ format: AVAudioFormat) -> AudioShape {
        AudioShape(sampleRate: format.sampleRate, channels: Int(format.channelCount))
    }

    /// The default input device's nominal rate and input channel count, as
    /// Core Audio reports them now; nil when either cannot be read.
    static func defaultInputShape() -> AudioShape? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              device != 0 else { return nil }

        var rate = Float64(0)
        size = UInt32(MemoryLayout<Float64>.size)
        address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &rate) == noErr, rate > 0 else { return nil }

        address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                             mScope: kAudioObjectPropertyScopeInput,
                                             mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return nil }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, raw) == noErr else { return nil }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        let channels = list.reduce(0) { $0 + Int($1.mNumberChannels) }
        guard channels > 0 else { return nil }
        return AudioShape(sampleRate: rate, channels: channels)
    }

    /// Bring the graph back: a few tries while the device settles, then one
    /// without voice processing, then — only then — one error
    /// (`CaptureRecovery`). One run at a time; a newer one replaces it.
    /// `wantedUp` stays set after a failure, so the next configuration
    /// change runs this again.
    private func recover(idleFuse: Bool) {
        recovery?.cancel()
        recovery = Task { [weak self] in
            let outcome = await CaptureRecovery.run(
                sleep: { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
                stillWanted: { [weak self] in
                    guard let self, !Task.isCancelled else { return false }
                    return self.wantedUp && !self.graphUp && !self.externalInput
                },
                start: { [weak self] plain in
                    guard let self else { throw CancellationError() }
                    // Only when voice processing is what the failed tries
                    // asked for: with a call on the microphone they were
                    // plain already, and it must come back after the call.
                    if plain, self.echoCancellationActive { self.voiceProcessingRefused = true }
                    try self.start()
                },
                log: { Log.write("audio: \($0)") })
            guard let self, !Task.isCancelled else { return }
            self.recovery = nil
            switch outcome {
            case .restarted(let plain, let attempts):
                Log.write("audio: microphone back on attempt \(attempts)"
                          + (plain && self.voiceProcessingRefused
                             ? " — WITHOUT voice processing (this device refused it); no echo cancellation until the audio device changes" : ""))
                // `start()` cancels a pending teardown; a graph that was
                // on its way down must still go down.
                if idleFuse { self.scheduleTeardown(after: 60) }
                self.onRestarted?()
            case .abandoned:
                break
            case .failed(let why):
                self.voiceProcessingRefused = false
                Log.write("audio: MICROPHONE DEAD — every restart failed (\(why)); waiting for the next audio device change")
                // One quiet status, not a bubble per failed ladder: each
                // hold press runs the ladder again, and on 2026-11-13 each
                // one put the same raw error into the conversation.
                self.noteMicrophone(dead: true, message: Self.deadMessage)
            }
        }
    }

    /// `start()`, and if it throws, the same recovery a device change gets
    /// instead of one error and a dead microphone. True when the graph is
    /// up on return; false means it is being brought up (or has failed, and
    /// `onError` has said so).
    @discardableResult
    func startOrRecover() -> Bool {
        if recovery != nil, !graphUp {
            // Already being brought up; a second ladder would only reset it.
            teardown?.cancel(); teardown = nil
            wantedUp = true
            return false
        }
        do {
            try start()
            return true
        } catch {
            Log.write("audio: graph failed to start (\(error)) — retrying")
            recover(idleFuse: false)
            return false
        }
    }

    /// The default input or output device changed while the graph was down
    /// and wanted — which is the state a failed recovery leaves. A stopped
    /// engine is not promised a configuration-change notification, so this
    /// is what makes "try again on the next change" true.
    private static let deviceNotices = DispatchQueue(label: "moe.audio-device-notices")
    private func listenForDefaultDeviceChanges() {
        for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice] {
            var address = AudioObjectPropertyAddress(mSelector: selector,
                                                     mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            // Not the main queue: Core Audio waits on the queue it is given
            // (`MicNeighbours.notices`).
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, Self.deviceNotices) { [weak self] _, _ in
                Task { @MainActor in
                    guard let self else { return }
                    // Kept for a device that is no longer the one in use.
                    if self.voiceProcessingKept, !self.graphUp { self.closeMain() }
                    guard self.wantedUp, !self.graphUp, !self.externalInput,
                          self.recovery == nil else { return }
                    self.deviceChanged()
                }
            }
        }
    }

    private func startDrain() {
        let ring = self.ring
        let pipeline = self.pipeline
        let signal = self.signal
        drain = Task.detached(priority: .userInitiated) {
            var scratch = [Float](repeating: 0, count: ring.capacity)
            for await _ in signal {
                if ring.takeOverflow() {
                    Log.write("audio: ring overflow — input dropped (consumer stalled)")
                }
                let rate = ring.rate
                let n = ring.read(into: &scratch)
                guard n > 0 else { continue }
                await pipeline.ingest(Array(scratch[0..<n]), rate: rate)
            }
        }
    }

    // MARK: - Lifecycle

    /// Bring the microphone up if it is not: through voice processing when
    /// a turn wants it, plain otherwise (`MicProcessing`). Cheap when it
    /// already is.
    func start() throws {
        teardown?.cancel(); teardown = nil
        wantedUp = true
        guard !externalInput else { return }
        if isRunning || settingUp != nil { return }
        // Idle and wanted idle: the plain microphone is already open.
        if plainRunning, !turn { return }
        do {
            try bringUp(forPlayback: false)
            lastStartFailed = false
        } catch {
            // The next try gets a new engine (`MicEngineRenewal`).
            lastStartFailed = true
            throw error
        }
    }

    /// Whether voice processing may be used now. Touches no engine. Never
    /// while a call app holds the microphone: the call would lose the user.
    private func decideVoiceProcessing() {
        // A dedicated call app is believed at once, as before; a browser is
        // left to the watchdog, which waits for it to hold (`CallMicDebounce`).
        if let call = callAppsOnMicrophone().first(where: { !$0.isBrowser }) {
            callHolding = call.name
        }
        echoCancellationHeldBy = callHolding
        echoCancellationActive = echoCancellation && callHolding == nil && !voiceProcessingRefused
    }

    /// Set the main engine up — voice processing, nodes connected, tap
    /// installed, prepared. Only when it is about to start: setting voice
    /// processing up changes the microphone for every app, started or not
    /// (`closeMain`). Must run with the main engine stopped, because it
    /// swaps the unit for a duplex VoiceProcessingIO and re-shapes the buses.
    private func configureMain() throws {
        // Never retry on an engine that just failed, and never switch voice
        // processing off in place: on macOS 27 that leaves the input node
        // reading 2 ch / 44.1 kHz for good (`MicEngineRenewal`).
        if let why = MicEngineRenewal.before(lastStartFailed: lastStartFailed,
                                             voiceProcessingOnEngine: engine.inputNode.isVoiceProcessingEnabled,
                                             voiceProcessingWanted: echoCancellationActive) {
            renewEngine(why)
        }
        var renewed = false
        var input = engine.inputNode
        var output = engine.outputNode
        if echoCancellationActive {
            voiceProcessingSetUp = true
            if !input.isVoiceProcessingEnabled {
                // The plain engine closes first. It hears nothing across the
                // change, its configuration notice would read as a device
                // change and end the turn, and open it makes the change
                // slower: first processed buffer at 688 ms, against 403 ms
                // with it closed first (2026-12-01). Opened by the press it
                // delivered nothing before the change, so it no longer is.
                stopPlain()
                try input.setVoiceProcessingEnabled(true)
            }
            if !output.isVoiceProcessingEnabled { try output.setVoiceProcessingEnabled(true) }
            // The canceller ducks every other app's audio by default. That
            // is the "music goes quiet when Moe listens" complaint, and it
            // is a setting, not a law.
            input.voiceProcessingOtherAudioDuckingConfiguration =
                AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false,
                                                                      duckingLevel: .min)
        } else if output.isVoiceProcessingEnabled {
            // The input side was checked above; the output side alone is
            // not known to go stale, and a new engine is the same answer.
            renewEngine(.voiceProcessingOff)
            renewed = true
            input = engine.inputNode
            output = engine.outputNode
        }

        // Read the shape back — never assume it. Observed 3 channels on one
        // run and 7 on another, on the same machine.
        var micFormat = input.outputFormat(forBus: 0)
        // Plain, the node must read what the microphone is. A node that
        // does not was left stale by something before us: a new engine,
        // once, and its reading is taken whatever it says.
        if !renewed, let why = MicEngineRenewal.after(node: Self.shape(micFormat),
                                                      device: Self.defaultInputShape(),
                                                      voiceProcessing: echoCancellationActive) {
            renewEngine(why)
            input = engine.inputNode
            output = engine.outputNode
            micFormat = input.outputFormat(forBus: 0)
        }
        guard micFormat.sampleRate > 0, micFormat.channelCount > 0 else {
            throw NSError(domain: "Moe.Audio", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "no microphone input (is one connected?)"])
        }
        let outHW = output.inputFormat(forBus: 0)

        engine.connect(player, to: speed, format: playbackFormat)
        engine.connect(speed, to: engine.mainMixerNode, format: playbackFormat)
        engine.connect(cuePlayer, to: engine.mainMixerNode, format: cueFormat)
        // Never nil: nil re-derives from a bus that just changed shape,
        // which is what produces -10875 "format not supported" at start().
        engine.connect(engine.mainMixerNode, to: output,
                       format: AVAudioFormat(standardFormatWithSampleRate: outHW.sampleRate,
                                             channels: outHW.channelCount) ?? outHW)

        let ring = self.ring
        let wake = self.wake
        let rate = micFormat.sampleRate
        // Through MoeObjC: `installTapOnBus:` raises an Objective-C exception
        // on a format mismatch after a device change, which Swift cannot
        // catch and which corrupts the concurrency runtime on its way out
        // (2026-09-30). Thrown instead, it reaches whatever already handles a
        // graph that failed to start.
        try MoeObjC.catchException {
        input.installTap(onBus: 0, bufferSize: 1024, format: micFormat) { buffer, _ in
            // Render thread. Channel 0 is the echo-cancelled microphone; the
            // rest are the canceller's reference channels.
            guard let channels = buffer.floatChannelData else { return }
            let n = Int(buffer.frameLength)
            guard n > 0, ring.admit(SampleRing.mainSource, rate: rate) else { return }
            ring.write(channels[0], count: n)
            wake.yield(())
        }
        }
        engine.prepare()
        mainConfigured = true
    }

    /// Open the microphone the way `MicProcessing` says it should be now.
    /// The main engine is set up only if it is the one being started.
    private func bringUp(forPlayback: Bool) throws {
        completeSetUpNow()
        let wasActive = echoCancellationActive
        let cold = !graphUp
        resting = false
        if cold { ring.clear() }           // samples from the last source, if any
        // Every time: nobody watches for calls while the microphone is closed.
        decideVoiceProcessing()
        // Kept from the last turn, and no longer what this start may use: a
        // call has the microphone, or the devices are not the ones it was
        // set up on.
        if voiceProcessingKept, !echoCancellationActive || Self.defaultDevices() != keptDevices {
            closeMain()
        }
        let want = MicProcessing.source(wanted: true, available: echoCancellationActive,
                                        turn: turn, playing: forPlayback || playbackBusy())
        if want == .processed, turn, echoCancellationActive, !mainConfigured,
           recovery == nil, !lastStartFailed {
            // Voice processing has to be set up, which takes about a second
            // on the owner's Mac (1.0–1.5 s measured, 2026-12-02). On the
            // main thread that was a second in which a key press showed
            // nothing. So the bridge starts hearing now, the setting up goes
            // to its own thread, and this returns.
            // The bridge first: everything after it here takes time (asking
            // an engine for its input node alone did, 110 ms to the first
            // audio against 55–92 ms with the bridge opened first).
            let asked = callClock()
            openBridge()
            if let why = MicEngineRenewal.before(lastStartFailed: lastStartFailed,
                                                 voiceProcessingOnEngine: engine.inputNode.isVoiceProcessingEnabled,
                                                 voiceProcessingWanted: true) {
                renewEngine(why)
            }
            stopPlain()
            voiceProcessingSetUp = true
            beginSetUp(askedAt: asked)
            knownDevices = Self.defaultDevices()
            noteMicrophone(dead: false)
            if wasActive != echoCancellationActive { onEchoCancellationChanged?(echoCancellationActive) }
            watchCallApps()
            watchCapture()
            return
        }
        if want == .processed || !echoCancellationActive {
            let asked = callClock()
            do {
                if !mainConfigured {
                    // Setting voice processing up is the slow part, and the
                    // device changes mode during it. A turn hears through
                    // the bridge meanwhile (`BridgeMic`), so it opens before
                    // any of that begins.
                    if turn, echoCancellationActive { openBridge() }
                    try configureMain()
                }
                // After the bridge, which is preferred while a turn is set
                // up. Asked for first, the processed microphone is never
                // let in: a press with the microphone closed heard nothing
                // until the watchdog restarted it (2026-11-30, when setting
                // up opened the plain microphone instead).
                ring.prefer(SampleRing.mainSource)
                try engine.start()
            } catch {
                closeMain()
                ring.prefer(SampleRing.plainSource)
                throw error
            }
            isRunning = true
            // Running, the call watchdog is what gives the microphone up.
            neighbours.unwatch()
            // The plain microphone, if it was open, closes once the
            // processed one is delivering. Starting the processed one
            // stalls it for ~100–200 ms anyway (the device changes mode),
            // but closing it first would add its own stop to that.
            if plainRunning { handOverToMain(askedAt: asked) } else { timeProcessedReady(askedAt: asked) }
        } else {
            try startPlain()
        }
        knownDevices = Self.defaultDevices()
        noteMicrophone(dead: false)
        logGraphUp()
        // Up processed for playback alone (a restart under a reply, an
        // aside): it goes back to plain once the sound is out, like a turn.
        if isRunning, echoCancellationActive, !turn { scheduleRelease() }
        if wasActive != echoCancellationActive { onEchoCancellationChanged?(echoCancellationActive) }
        watchCallApps()
        watchCapture()
    }

    /// What the main engine needs to be set up and started for a turn, in
    /// a form another thread may carry.
    private struct SetUpWork: @unchecked Sendable {
        let engine: AVAudioEngine
        let player: AVAudioPlayerNode
        let speed: AVAudioUnitTimePitch
        let cuePlayer: AVAudioPlayerNode
        let playbackFormat: AVAudioFormat
        let cueFormat: AVAudioFormat
        let ring: SampleRing
        let wake: AsyncStream<Void>.Continuation
    }

    /// `configureMain` and the start, for a turn with voice processing, on
    /// whatever thread calls it. Touches nothing but the engine it is given.
    nonisolated private static func setUpProcessed(_ work: SetUpWork) throws {
        let engine = work.engine
        let input = engine.inputNode
        let output = engine.outputNode
        if !input.isVoiceProcessingEnabled { try input.setVoiceProcessingEnabled(true) }
        if !output.isVoiceProcessingEnabled { try output.setVoiceProcessingEnabled(true) }
        input.voiceProcessingOtherAudioDuckingConfiguration =
            AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false,
                                                                  duckingLevel: .min)
        let micFormat = input.outputFormat(forBus: 0)
        guard micFormat.sampleRate > 0, micFormat.channelCount > 0 else {
            throw NSError(domain: "Moe.Audio", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "no microphone input (is one connected?)"])
        }
        let outHW = output.inputFormat(forBus: 0)
        engine.connect(work.player, to: work.speed, format: work.playbackFormat)
        engine.connect(work.speed, to: engine.mainMixerNode, format: work.playbackFormat)
        engine.connect(work.cuePlayer, to: engine.mainMixerNode, format: work.cueFormat)
        engine.connect(engine.mainMixerNode, to: output,
                       format: AVAudioFormat(standardFormatWithSampleRate: outHW.sampleRate,
                                             channels: outHW.channelCount) ?? outHW)
        let ring = work.ring
        let wake = work.wake
        let rate = micFormat.sampleRate
        try MoeObjC.catchException {
        input.installTap(onBus: 0, bufferSize: 1024, format: micFormat) { buffer, _ in
            guard let channels = buffer.floatChannelData else { return }
            let n = Int(buffer.frameLength)
            guard n > 0, ring.admit(SampleRing.mainSource, rate: rate) else { return }
            ring.write(channels[0], count: n)
            wake.yield(())
        }
        }
        engine.prepare()
        try engine.start()
    }

    /// Set the main engine up and start it, off the main thread. Until
    /// `finishSetUp` nothing on the main thread touches the engine: whatever
    /// needs it first waits for this (`completeSetUpNow`).
    private func beginSetUp(askedAt asked: Double) {
        setUpCount += 1
        let run = SetUp(id: setUpCount, askedAt: asked)
        settingUp = run
        let work = SetUpWork(engine: engine, player: player, speed: speed, cuePlayer: cuePlayer,
                             playbackFormat: playbackFormat, cueFormat: cueFormat, ring: ring, wake: wake)
        Self.setUpQueue.async { [weak self] in
            do { try Self.setUpProcessed(work) } catch { run.fail(error) }
            run.done.signal()
            Task { @MainActor in self?.finishSetUp(run) }
        }
    }

    /// The setting up is over: take the engine into the graph, or deal with
    /// its failure the way a failed start is dealt with.
    private func finishSetUp(_ run: SetUp) {
        guard let current = settingUp, current === run else { return }
        settingUp = nil
        if let error = run.error {
            Log.write("audio: voice processing would not start for the turn (\(error)) — restarting the microphone")
            pendingCue = nil
            lastStartFailed = true
            let idleFuse = teardown != nil
            takeDown()
            recover(idleFuse: idleFuse)
            return
        }
        mainConfigured = true
        lastStartFailed = false
        // The bridge keeps the ring until the processed microphone's next
        // buffer claims it.
        ring.prefer(SampleRing.mainSource)
        isRunning = true
        neighbours.unwatch()
        timeProcessedReady(askedAt: run.askedAt)
        logGraphUp()
        if let cue = pendingCue {
            pendingCue = nil
            self.cue(cue)
        }
        // The press was a tap, or the turn is already over: it goes back to
        // plain the way any turn does.
        if !turn { scheduleRelease() }
    }

    /// Something needs the engine now. Wait for the setting up, on this
    /// thread, and finish it here.
    private func completeSetUpNow() {
        guard let run = settingUp else { return }
        run.done.wait()
        finishSetUp(run)
    }

    private func logGraphUp() {
        let fmt = isRunning ? engine.inputNode.outputFormat(forBus: 0) : plainEngine.inputNode.outputFormat(forBus: 0)
        let vp: String
        if echoCancellationActive {
            vp = isRunning ? "\(MicProcessing.Source.processed), ducking off" : "\(MicProcessing.Source.plain)"
        } else {
            vp = echoCancellationHeldBy.map { "off (\($0) has the microphone)" }
                ?? (voiceProcessingRefused ? "off (this device refused it)" : "off")
        }
        Log.write("audio: graph up (\(Int(fmt.sampleRate)) Hz × \(fmt.channelCount) in, voice processing \(vp))")
    }

    /// Open the plain microphone. Input only, nothing connected to the
    /// output: it exists so that an open-but-idle microphone sounds to
    /// every other app the way it does without Moe.
    private func startPlain() throws {
        guard !plainRunning else { return }
        var input = plainEngine.inputNode
        var format = input.outputFormat(forBus: 0)
        if MicEngineRenewal.after(node: Self.shape(format), device: Self.defaultInputShape(),
                                  voiceProcessing: false) != nil {
            renewPlainEngine()
            input = plainEngine.inputNode
            format = input.outputFormat(forBus: 0)
        }
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "Moe.Audio", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "no microphone input (is one connected?)"])
        }
        let ring = self.ring
        let wake = self.wake
        let rate = format.sampleRate
        // Only when nothing processed is delivering: a plain microphone
        // opened to take over from it claims the ring on its first buffer.
        if !isRunning { ring.prefer(SampleRing.plainSource) }
        try MoeObjC.catchException {
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            guard let channels = buffer.floatChannelData else { return }
            let n = Int(buffer.frameLength)
            guard n > 0, ring.admit(SampleRing.plainSource, rate: rate) else { return }
            ring.write(channels[0], count: n)
            wake.yield(())
        }
        }
        plainEngine.prepare()
        do {
            try plainEngine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        plainRunning = true
    }

    private func stopPlain() {
        guard plainRunning else { return }
        plainEngine.inputNode.removeTap(onBus: 0)
        plainEngine.stop()
        plainRunning = false
        ring.vacate(SampleRing.plainSource)
    }

    /// Both engines down and the main one no longer set up: what a device
    /// change, a silent tap or a change of voice processing needs before
    /// `start()` builds it again.
    private func takeDown(lost: Bool = true, keep: Bool = false) {
        release?.cancel(); release = nil
        if isRunning {
            player.stop()
            if lost { onPlaybackLost?() }
        }
        closeMain(keep: keep)
        stopPlain()
    }

    /// May the main engine stay set up now that it is stopping? Only one
    /// that is whole, on a device that took voice processing, with nobody
    /// else on the microphone.
    private func mayKeepSetUp() -> Bool {
        guard keepsVoiceProcessingSetUp, voiceProcessingSetUp, mainConfigured,
              echoCancellation, echoCancellationActive, !lastStartFailed else { return false }
        return MicProcessing.mayKeepSetUp(others: othersOnMicrophone())
    }

    /// Someone else has started listening to the microphone while voice
    /// processing was kept set up: give it back to them as it is.
    private func letGoKept(_ why: MicNeighbours.Arrival = .microphone) {
        guard voiceProcessingKept else { return }
        switch why {
        case .microphone: Log.write("audio: another app is on the microphone — voice processing let go so it hears you")
        case .sound: Log.write("audio: another app started playing sound — voice processing let go so it is not turned down")
        }
        closeMain()
    }

    /// The main engine down, and any voice processing gone with it.
    ///
    /// **Stopping is not enough.** Measured on the owner's MacBook Pro
    /// (macOS 27.2), 2026-11-30: setting voice processing up, without ever
    /// starting the engine or opening an input, put the built-in microphone
    /// in its raw 3-channel mode for every app. `engine.stop()` left it
    /// there. Letting the engine go put it back to 1 channel within 10 ms
    /// (three of three), and so did switching voice processing off. Moe kept
    /// a stopped engine set up, so the microphone stayed raw until Moe quit.
    /// That day the far end of a Telegram call could barely hear the owner
    /// until they quit Moe.
    ///
    /// **Kept, when nobody else is listening** (`keep`, from
    /// `mayKeepSetUp`). The raw mode costs only those on the microphone, and
    /// setting voice processing up again costs every turn its first word
    /// (`MicProcessing.mayKeepSetUp`). Then the engine is stopped and left
    /// set up, and `neighbours` lets it go when anyone arrives.
    private func closeMain(keep: Bool = false) {
        // Never under a setting up that is still running on its own thread.
        // (Its failure path comes back here with it already cleared.)
        completeSetUpNow()
        if keep, voiceProcessingSetUp, mainConfigured {
            // Asked again of one already kept (`stop()` after a turn's
            // rest): nothing has changed, and the watch goes on.
            let already = !isRunning && neighbours.watching
            engine.stop()
            isRunning = false
            closeBridge()
            ring.vacate(SampleRing.mainSource)
            if !already {
                keptDevices = Self.defaultDevices()
                neighbours.watch()
                let seconds = MicProcessing.keepSeconds(playing: othersPlayingSound())
                Log.write(String(format: "audio: voice processing kept set up for the next turn, %.0f s — nobody else is on the microphone%@",
                                 seconds, seconds < MicProcessing.keepForSeconds ? ", another app is playing sound" : ""))
                // Not for ever: while it is set up macOS keeps every other
                // app's sound turned down (`MicProcessing.keepForSeconds`).
                keptGeneration &+= 1
                let generation = keptGeneration, keptAt = Date()
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(seconds))
                    guard let self, self.keptGeneration == generation, self.voiceProcessingKept,
                          MicProcessing.shouldLetGo(keptAt: keptAt, now: Date(), after: seconds) else { return }
                    Log.write(String(format: "audio: voice processing let go after %.0f s with no turn — other apps' sound is back to full volume",
                                     seconds))
                    self.closeMain()
                }
            }
            return
        }
        neighbours.unwatch()
        if isRunning || mainConfigured || voiceProcessingSetUp {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        isRunning = false
        mainConfigured = false
        closeBridge()
        if voiceProcessingSetUp { renewEngine(.microphoneClosed) }
        ring.vacate(SampleRing.mainSource)
    }

    private func openBridge() {
        closeBridge()
        // Before it opens: its first buffer may arrive at once.
        ring.prefer(SampleRing.bridgeSource)
        bridge = BridgeMic(ring: ring, wake: wake)
        if bridge == nil { Log.write("audio: no bridge on this microphone — a turn is heard from its first processed buffer") }
    }

    private func closeBridge() {
        guard let open = bridge else { return }
        open.stop()
        bridge = nil
        ring.vacate(SampleRing.bridgeSource)
    }

    // MARK: - Capture watchdog

    /// While the graph is up, look once a second at whether the tap has
    /// delivered anything (`CaptureWatchdog`). The render thread's whole
    /// part in this is one atomic add per buffer in `SampleRing.write`.
    private func watchCapture() {
        captureWatch?.cancel()
        captureWatchdog.graphStarted(delivered: ring.deliveries, now: callClock())
        captureWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self, self.graphUp, !self.externalInput else { return }
                switch self.captureWatchdog.observe(delivered: self.ring.deliveries,
                                                    speaking: self.playbackBusy(),
                                                    now: self.callClock()) {
                case .healthy:
                    // Buffers are arriving: whatever was said is over.
                    self.noteMicrophone(dead: false)
                    continue
                case .waiting:
                    continue
                case .restart(let attempt):
                    Log.write("audio: a running graph has stopped delivering microphone buffers — restarting it (\(attempt) of \(self.captureWatchdog.maxRestarts)) — \(self.microphoneFacts())")
                    self.restartForSilence()
                    return
                case .giveUp:
                    Log.write("audio: MICROPHONE SILENT — \(self.captureWatchdog.maxRestarts) restarts brought no buffers; leaving the graph alone until they arrive or the audio device changes — \(self.microphoneFacts())")
                    self.noteMicrophone(dead: true, message: Self.silentMessage)
                }
            }
        }
    }

    /// What was true when the tap went quiet, for the log. From 2026-11-17 to
    /// 11-29 the watchdog asked for 166 restarts, all with the voice state
    /// off, and the log could not say why: not whether the plain
    /// engine still ran, what the device read beside its node, or who else
    /// had the microphone. Reads properties only; opens nothing.
    private func microphoneFacts() -> String {
        let open = isRunning ? engine : plainEngine
        let device = Self.defaultInputShape().map(\.description) ?? "unknown"
        let me = getpid()
        let others = ((try? ProcessList.all()) ?? [])
            .filter { $0.isRunningInput && $0.pid != me }
            .map { $0.bundleID.isEmpty ? "pid \($0.pid)" : $0.bundleID }
        return "\(isRunning ? "main" : "plain") engine \(open.isRunning ? "running" : "STOPPED"), "
            + "node \(Self.shape(open.inputNode.outputFormat(forBus: 0))), device \(device), "
            + "main engine \(mainConfigured ? "set up" : "not set up"), "
            + "others on the microphone: \(others.isEmpty ? "none" : others.joined(separator: ", "))"
    }

    /// Down and up again because the tap went quiet. Playback in flight is
    /// lost, as on a device change — which is why the watchdog never asks
    /// for this while Moe is speaking.
    private func restartForSilence() {
        let idleFuse = teardown != nil
        takeDown()
        do {
            try start()
        } catch {
            Log.write("audio: restart after silence failed (\(error)) — retrying")
            recover(idleFuse: idleFuse)
            return
        }
        if idleFuse { scheduleTeardown(after: 60) }
        onRestarted?()
    }

    /// While the graph is up, ask Core Audio every `callCheckSeconds` who
    /// has the microphone. A call app arriving takes voice processing off
    /// at once (its far end hears nothing until then); one leaving brings
    /// it back. Either way the graph restarts, like a device change.
    private func watchCallApps() {
        callWatch?.cancel()
        guard echoCancellation else { return }
        callWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64((self?.callCheckSeconds ?? 2) * 1_000_000_000))
                guard !Task.isCancelled, let self, self.graphUp, !self.externalInput else { return }
                let decision = self.callDebounce.observe(
                    holders: self.callAppsOnMicrophone(),
                    cancellerOn: self.echoCancellationActive,
                    speaking: self.playbackBusy(),
                    now: self.callClock())
                switch decision {
                case .keep:
                    continue
                case .giveUp(let app):
                    Log.write("audio: \(app) is on the microphone, voice processing off so it hears you")
                    self.callHolding = app
                case .takeBack:
                    self.callHolding = nil
                    // Nothing to take back on a device that refused it: a
                    // restart here would only repeat the refusal, every
                    // ten seconds, for as long as the device stayed.
                    if self.voiceProcessingRefused { continue }
                    Log.write("audio: call app gone, voice processing back on")
                }
                self.restartForVoiceProcessing()
                return
            }
        }
    }

    // MARK: - Turns

    /// A turn wants voice processing, or no longer does.
    ///
    /// **Why the engine stops between turns, not "on, bypassed".** This
    /// used to keep voice processing running for as long as the graph was
    /// up and only set the unit's bypass property while idle. The bypass stops the unit's own DSP — about a fifth of a core
    /// — but not the unit, and a running unit holds the built-in
    /// microphone in its processed mode for every process on the Mac: a
    /// plain client's level fell ~30 dB beside one (measured 2026-09-02).
    /// Browser calls, Telegram, dictation apps and recorders all got a
    /// worse microphone because Moe was idle in the menu bar, for the minute
    /// after every turn and the whole day in wake-word mode.
    ///
    /// **Why the engine goes, not just stops.** From 2026-11-16 to 11-30 a
    /// stopped engine was kept set up so the next press was fast. It held no
    /// input, so it looked harmless; it still kept the microphone in its raw
    /// mode (`closeMain`). So voice processing is set up when a turn or
    /// Moe's voice needs it, and taken away after.
    ///
    /// **What that costs.** Measured on the owner's MacBook Pro, 2026-11-30,
    /// with no input open: setting it up took 243–344 ms and letting it go
    /// 112–116 ms; with the microphone open, 0.5–1.6 s to a first processed
    /// buffer (12-01, 12-02). The old 164–190 ms was with it already set up.
    /// A turn does not wait for it: `BridgeMic` hears the turn meanwhile,
    /// less the 110–389 ms the microphone itself is quiet while it changes
    /// mode. `Moe --mic-probe` measures the whole of it.
    ///
    /// What still holds from the bypass days, and is why `needsCanceller`
    /// keeps every capturing state on: the processed microphone is ~25 dB
    /// louder than the plain one (its automatic gain), and the bypassed
    /// first attempt at this halved transcription confidence. A turn is
    /// heard through voice processing from its first processed buffer on,
    /// and through the bridge, brought up to the same level, until then.
    func setTurn(_ on: Bool) {
        guard turn != on else { return }
        turn = on
        if on {
            release?.cancel(); release = nil
            promote(forPlayback: false)
        } else {
            scheduleRelease()
        }
    }

    /// Start the processed engine under an open plain microphone, or after
    /// a release. Nothing to do while the graph is down: `start()` brings
    /// it up the right way when it is next wanted.
    private func promote(forPlayback: Bool) {
        guard wantedUp, !externalInput, !isRunning, settingUp == nil, recovery == nil, graphUp || resting else { return }
        do {
            try bringUp(forPlayback: forPlayback)
        } catch {
            Log.write("audio: voice processing would not start for the turn (\(error)) — restarting the microphone")
            let idleFuse = teardown != nil
            takeDown()
            recover(idleFuse: idleFuse)
        }
    }

    /// The processed engine is starting under the plain one: the plain one
    /// keeps feeding the ring until the processed one's first buffer
    /// claims it, then closes.
    private func handOverToMain(askedAt asked: Double) {
        Task { [weak self] in
            for _ in 0..<200 {   // up to 2 s
                guard let self, self.isRunning, self.plainRunning else { return }
                if self.ring.owner == SampleRing.mainSource { break }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            guard let self, self.isRunning else { return }
            self.noteProcessedReady(askedAt: asked, handedOver: self.ring.owner == SampleRing.mainSource)
            self.stopPlain()
        }
    }

    /// Nothing plain to hand over from: the timing to record, and the
    /// bridge, if this start opened one, to close once the processed
    /// microphone has the ring.
    private func timeProcessedReady(askedAt asked: Double) {
        guard echoCancellationActive else { return }
        let opened = bridge
        Task { [weak self] in
            for _ in 0..<200 {
                guard let self, self.isRunning else { return }
                if self.ring.owner == SampleRing.mainSource { break }
                try? await Task.sleep(nanoseconds: 10_000_000)
            }
            guard let self, self.isRunning else { return }
            // Not a later start's: that one has its own wait.
            if let opened, self.bridge === opened { self.closeBridge() }
            self.noteProcessedReady(askedAt: asked, handedOver: self.ring.owner == SampleRing.mainSource)
        }
    }

    private func noteProcessedReady(askedAt asked: Double, handedOver: Bool) {
        let ms = (callClock() - asked) * 1000
        lastProcessedReadyMs = handedOver ? ms : nil
        Log.write(handedOver
                  ? String(format: "audio: voice processing on (turn) — first processed buffer %.0f ms after the ask", ms)
                  : "audio: voice processing on (turn) — no processed buffer within 2 s; the plain microphone stops anyway")
    }

    /// The turn is over: give the microphone back plain once Moe has
    /// finished speaking and `MicProcessing.releaseAfterSeconds` has passed
    /// without another turn.
    private func scheduleRelease() {
        guard isRunning, echoCancellationActive, release == nil else { return }
        release = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(MicProcessing.releaseAfterSeconds * 1_000_000_000))
            while !Task.isCancelled, let self, self.playbackBusy() {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            guard !Task.isCancelled, let self else { return }
            self.release = nil
            guard !self.turn else { return }
            await self.demote()
        }
    }

    /// Processed → plain, or → closed if nothing wants the microphone.
    ///
    /// One after the other. The plain engine used to open under the
    /// processed one, but the microphone changes mode as voice processing
    /// goes, and that can stop an engine opened before it. A turn is over by
    /// now, so the gap costs pre-roll, not words; in wake-word mode it is
    /// how long after Moe stops talking the name is not yet heard.
    private func demote() async {
        guard isRunning, echoCancellationActive, !externalInput, !turn else { return }
        guard wantedUp else { return }   // `stop()` took it all down already
        // Only the idle fuse holds the graph up: nothing is listening, so
        // there is nothing to open the plain microphone for. Closing it also
        // skips the switch to the plain engine: from 2026-11-17 to 11-29, 58 of
        // the watchdog's 65 first restarts came straight after one, and all
        // 96 switches were made with the voice state off. Why that engine delivers nothing is
        // not known; where the microphone must stay open (the wake word) it
        // is still used, and `microphoneFacts` records what it finds.
        // Never under Moe's voice: processing stays on for that.
        let playing = playbackBusy()
        if MicProcessing.source(wanted: teardown == nil || playing, available: true,
                                turn: turn, playing: playing) == .none {
            rest()
            return
        }
        // A reply that began since the wait ended keeps it.
        if playing {
            scheduleRelease()
            return
        }
        rest()
        try? await Task.sleep(nanoseconds: 50_000_000)
        // A turn, Moe's voice, a start or a stop in that moment decided for
        // itself, and each clears `resting`.
        guard resting, wantedUp, !externalInput, !graphUp else { return }
        do {
            try bringUp(forPlayback: false)
        } catch {
            Log.write("audio: the plain microphone would not open (\(error)) — retrying")
            recover(idleFuse: teardown != nil)
        }
    }

    /// Close the microphone and let voice processing go.
    private func rest() {
        playbackPaused = false
        player.stop()
        cuePlayer.stop()
        closeMain(keep: mayKeepSetUp())
        stopPlain()
        resting = true
        Log.write("audio: \(MicProcessing.Source.none) — the turn is over")
    }

    /// Down and up again with the current voice-processing decision.
    /// Playback in flight is lost, as on a device change.
    private func restartForVoiceProcessing() {
        let idleFuse = teardown != nil
        takeDown()
        do {
            try start()
        } catch {
            // Voice processing refused on this device: plain input is
            // better than a dead microphone. Once more, without it.
            Log.write("audio: restart for voice processing failed (\(error)); retrying plain")
            // Remembered, not retried: this used to put the wish straight
            // back, and the call watchdog then asked for voice processing
            // again every ten seconds on a device that kept refusing it.
            if echoCancellationActive { voiceProcessingRefused = true }
            takeDown()
            do { try start() } catch {
                Log.write("audio: plain restart failed too: \(error)")
                voiceProcessingRefused = false
                recover(idleFuse: idleFuse)
                return
            }
        }
        if idleFuse { scheduleTeardown(after: 60) }
        onRestarted?()
    }

    /// Take the graph down now: tap removed, engine stopped, microphone off.
    func stop() {
        teardown?.cancel(); teardown = nil
        recovery?.cancel(); recovery = nil
        callWatch?.cancel(); callWatch = nil
        captureWatch?.cancel(); captureWatch = nil
        captureWatchdog = CaptureWatchdog()
        wantedUp = false
        resting = false
        stopPlayback()
        if isRunning { cuePlayer.stop() }
        guard graphUp || mainConfigured || voiceProcessingSetUp else { return }
        let wasUp = graphUp
        takeDown(lost: false, keep: mayKeepSetUp())
        if wasUp { Log.write("audio: graph down") }
    }

    /// Let the graph go if nothing asks for it again within `seconds`.
    func scheduleTeardown(after seconds: Double) {
        teardown?.cancel()
        teardown = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.stop()
        }
    }

    // MARK: - External input (meeting mode)

    /// The meeting's `MicCapture` owns the device from now on. Its 16 kHz
    /// buffers arrive through `feedExternalInput`; this graph stays down.
    func attachExternalInput() {
        stop()
        externalInput = true
        // Nothing from the old source may be read at the new source's rate.
        ring.clear()
        ring.rate = 16_000
        Log.write("audio: external input attached (meeting mic)")
    }

    func detachExternalInput() {
        guard externalInput else { return }
        externalInput = false
        ring.clear()
        Log.write("audio: external input detached")
    }

    /// One mono buffer from the meeting's mic, on its audio thread.
    nonisolated func feedExternalInput(_ buffer: AVAudioPCMBuffer) {
        guard let channels = buffer.floatChannelData else { return }
        let n = Int(buffer.frameLength)
        guard n > 0 else { return }
        ring.rate = buffer.format.sampleRate
        ring.write(channels[0], count: n)
        wake.yield(())
    }

    // MARK: - Playback

    /// 1 is as the voice speaks; `SpeakingSpeed.choices` are what is offered.
    /// The time-pitch unit takes 1/32…32; anything outside the offered range
    /// is clamped rather than trusted.
    func setSpeakingSpeed(_ rate: Double) {
        speakingRate = Float(SpeakingSpeed.clamped(rate))
        speed.rate = speakingRate
    }

    /// The rate the speed unit is running at now, for the `--mic-probe`.
    var speakingSpeedNow: Float { speed.rate }

    /// The synthesiser's rate. Reconnects the player, which is safe while
    /// the engine runs as long as the player is stopped first.
    func setPlaybackRate(_ rate: Double) {
        guard rate != playbackFormat.sampleRate,
              let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1) else { return }
        stopPlayback()
        completeSetUpNow()
        playbackFormat = format
        // Set up counts as well as running: a stopped main engine starts
        // again with what is connected now, not what was.
        if isRunning || mainConfigured {
            engine.disconnectNodeOutput(player)
            engine.disconnectNodeOutput(speed)
            engine.connect(player, to: speed, format: format)
            engine.connect(speed, to: engine.mainMixerNode, format: format)
        }
    }

    /// Queue samples on the player. Completion is reported through
    /// `onBufferHeard` when the hardware has played them — not when they
    /// were rendered — because that is the moment a person hears silence.
    @discardableResult
    func schedule(_ samples: [Float], tag: Int) -> Bool {
        // Moe's voice is playback through the canceller: if the microphone
        // is plain between turns, the processed engine comes up for it.
        ensureProcessedForPlayback()
        guard isRunning, engine.isRunning, !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: playbackFormat,
                                            frameCapacity: AVAudioFrameCount(samples.count)) else { return false }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { src in
            buffer.floatChannelData![0].update(from: src.baseAddress!, count: samples.count)
        }
        if !player.isPlaying, !playbackPaused { player.play() }
        let frames = samples.count
        player.scheduleBuffer(buffer, at: nil, options: [],
                              completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in self?.onBufferHeard?(frames, tag) }
        }
        return true
    }

    /// Playback goes out of the main engine only. Between turns that engine
    /// is stopped; start it, and let it go again once the sound is out.
    private func ensureProcessedForPlayback() {
        // Moe's voice cannot wait for a turn's setting up to finish by
        // itself: it would be dropped.
        completeSetUpNow()
        guard !isRunning, wantedUp, !externalInput, graphUp || resting else { return }
        promote(forPlayback: true)
        if !turn { scheduleRelease() }
    }

    /// The reply, held. Buffers already scheduled stay scheduled and new
    /// ones may still be added; none of it sounds until `resumePlayback`.
    private var playbackPaused = false

    func pausePlayback() {
        guard isRunning, !playbackPaused else { return }
        playbackPaused = true
        player.pause()
    }

    func resumePlayback() {
        guard playbackPaused else { return }
        playbackPaused = false
        if isRunning, !player.isPlaying { player.play() }
    }

    /// Drop everything queued on the player, now. `player.stop()` does not
    /// reliably call the completion handlers of what it drops, so the caller
    /// must forget its own count too.
    func stopPlayback() {
        playbackPaused = false
        if isRunning { player.stop() }
    }

    /// Quieten the reply without stopping it.
    ///
    /// Someone has started talking over Moe and it is not yet known whose
    /// voice it is. Stopping would be wrong if the answer turns out to be
    /// "the television"; carrying on at full volume would be rude if it
    /// turns out to be the person. Ducking is what a person does in the
    /// same half-second, and it is reversible, which stopping is not.
    ///
    /// Ramped, not switched (`DuckRamp`): −14 dB over 40 ms going down, back
    /// over 200 ms. An instant cut and an instant restore both read as a
    /// glitch; a fall this short is still the half-syllable a person takes
    /// to yield.
    func duck(_ on: Bool) {
        duckRamp?.cancel()
        let from = player.volume
        let to: Float = on ? DuckRamp.duckedGain : 1
        let steps = DuckRamp.steps(from: from, to: to, duration: on ? DuckRamp.downSeconds : DuckRamp.upSeconds)
        duckRamp = Task { @MainActor [weak self] in
            var elapsed = 0.0
            for step in steps {
                let wait = step.t - elapsed
                if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                guard !Task.isCancelled, let self else { return }
                elapsed = step.t
                self.player.volume = step.gain
            }
        }
    }
    private var duckRamp: Task<Void, Never>?

    /// A paused reply picking up again: from the ducked level, back up over
    /// the same 200 ms, so the first syllable after a pause is not a jolt.
    func fadeBackIn() {
        duckRamp?.cancel()
        player.volume = DuckRamp.duckedGain
        duck(false)
    }

    /// Playback latency after a buffer is scheduled, for the trace.
    var outputLatency: TimeInterval {
        isRunning ? engine.outputNode.presentationLatency : 0
    }

    // MARK: - Cues

    /// A short tone through the same graph, so the canceller hears it too.
    func cue(_ kind: Cue) {
        // A turn is being set up: the tone plays the moment it is, rather
        // than holding the main thread until then.
        if settingUp != nil {
            pendingCue = kind
            return
        }
        ensureProcessedForPlayback()
        guard isRunning, engine.isRunning else { return }
        let tones: [(Double, Double)]
        switch kind {
        case .wake:  tones = [(659.25, 0.07), (880.0, 0.09)]     // E5 → A5, up
        case .close: tones = [(659.25, 0.07), (523.25, 0.10)]    // E5 → C5, down
        }
        guard let buffer = Self.render(tones, format: cueFormat) else { return }
        if !cuePlayer.isPlaying { cuePlayer.play() }
        cuePlayer.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
    }

    private static func render(_ tones: [(Double, Double)], format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let rate = format.sampleRate
        let total = tones.reduce(0) { $0 + Int($1.1 * rate) }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total)) else { return nil }
        buffer.frameLength = AVAudioFrameCount(total)
        let out = buffer.floatChannelData![0]
        var i = 0
        for (hz, seconds) in tones {
            let n = Int(seconds * rate)
            for k in 0..<n {
                let t = Double(k) / rate
                let env = min(1, Double(k) / (rate * 0.008)) * min(1, Double(n - k) / (rate * 0.03))
                out[i] = Float(sin(2 * .pi * hz * t) * env * 0.12)
                i += 1
            }
        }
        return buffer
    }
}

// MARK: - Ring buffer

/// Single producer (the render thread), single consumer (the drain task).
/// Fixed storage, two counters, no locks.
final class SampleRing: @unchecked Sendable {
    let capacity: Int
    private let storage: UnsafeMutablePointer<Float>
    private let written = Atomic<Int>(0)
    private let consumed = Atomic<Int>(0)
    private let rateHz = Atomic<Int>(48_000)
    private let overflowed = Atomic<Bool>(false)
    private let delivered = Atomic<Int>(0)
    private let owning = Atomic<Int>(0)
    private let preferred = Atomic<Int>(0)

    /// The two engines and the bridge that can feed the ring. Only one writes at a time:
    /// the one that `owner` names.
    static let mainSource = 1
    static let plainSource = 2
    static let bridgeSource = 3

    /// Which engine is writing now (0: none yet).
    var owner: Int { owning.load(ordering: .acquiring) }

    /// Main actor: the engine that should take the ring over. It does so on
    /// its own first buffer, so the one before it keeps writing until then
    /// and a switch costs no audio.
    func prefer(_ source: Int) { preferred.store(source, ordering: .releasing) }

    /// Main actor: an engine has stopped; it owns nothing any more.
    func vacate(_ source: Int) {
        _ = owning.compareExchange(expected: source, desired: 0, ordering: .acquiringAndReleasing)
    }

    /// Render thread, before each write: may `source` write this buffer?
    /// The preferred engine claims the ring here. If another engine owned
    /// it, the claiming buffer itself is dropped — one buffer, ~21 ms —
    /// so the old writer's last write, which may be in flight on its own
    /// render thread at this instant, finishes before the new one starts:
    /// the ring has a single producer at any moment.
    func admit(_ source: Int, rate: Double) -> Bool {
        let current = owning.load(ordering: .acquiring)
        if current == source { return true }
        guard preferred.load(ordering: .acquiring) == source else { return false }
        owning.store(source, ordering: .releasing)
        rateHz.store(Int(rate), ordering: .relaxed)
        return current == 0
    }

    /// How many buffers the producer has handed over, ever. One wait-free
    /// add per buffer on the render thread; read from the main actor by the
    /// capture watchdog, which only asks whether it moved.
    var deliveries: Int { delivered.load(ordering: .relaxed) }

    /// Samples ever written. For `--mic-probe`, which counts the audio a
    /// switch between engines loses.
    var samplesWritten: Int { written.load(ordering: .acquiring) }

    init(capacity: Int) {
        self.capacity = capacity
        storage = .allocate(capacity: capacity)
        storage.initialize(repeating: 0, count: capacity)
    }

    deinit { storage.deallocate() }

    var rate: Double {
        get { Double(rateHz.load(ordering: .relaxed)) }
        set { rateHz.store(Int(newValue), ordering: .relaxed) }
    }

    /// Everything unread is forgotten. For the consumer side, between
    /// sources — never while the producer is writing.
    func clear() {
        consumed.store(written.load(ordering: .acquiring), ordering: .releasing)
    }

    /// True once, if input was ever dropped. Read by the drain task, which
    /// may log; the render thread must not.
    func takeOverflow() -> Bool {
        overflowed.exchange(false, ordering: .relaxed)
    }

    /// Producer side. If the consumer has fallen more than a whole ring
    /// behind, the incoming samples are dropped rather than the old ones
    /// overwritten under the reader.
    func write(_ src: UnsafePointer<Float>, count: Int) {
        // Before the overflow check: a stalled consumer is still a live
        // microphone, and this counts the microphone.
        delivered.wrappingAdd(1, ordering: .relaxed)
        let w = written.load(ordering: .relaxed)
        let r = consumed.load(ordering: .acquiring)
        guard w - r + count <= capacity else {
            overflowed.store(true, ordering: .relaxed)
            return
        }
        var i = 0
        while i < count {
            let pos = (w + i) % capacity
            let run = min(count - i, capacity - pos)
            (storage + pos).update(from: src + i, count: run)
            i += run
        }
        written.store(w + count, ordering: .releasing)
    }

    /// Consumer side. Returns how many samples were copied into `into`.
    func read(into dst: inout [Float]) -> Int {
        let w = written.load(ordering: .acquiring)
        let r = consumed.load(ordering: .relaxed)
        let n = min(w - r, dst.count)
        guard n > 0 else { return 0 }
        dst.withUnsafeMutableBufferPointer { out in
            var i = 0
            while i < n {
                let pos = (r + i) % capacity
                let run = min(n - i, capacity - pos)
                (out.baseAddress! + i).update(from: storage + pos, count: run)
                i += run
            }
        }
        consumed.store(r + n, ordering: .releasing)
        return n
    }
}
