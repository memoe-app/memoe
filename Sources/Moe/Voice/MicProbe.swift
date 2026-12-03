import AVFoundation
import CoreAudio
import Foundation
import MoeMeeting
import MoeVoice
import Synchronization

/// `Moe --mic-probe`: what Moe's microphone does to the Mac, before, during
/// and after a simulated turn, with the real `AudioFrontEnd`.
///
/// It answers the question the owner asked on 2026-11-16 — "is Memoe
/// making my microphone worse?" — from the artefact: whether a
/// voice-processing unit is running in this process, what the input node
/// reads (a processed node reads 9 channels on a MacBook Pro), what the
/// device itself reports, and which processes Core Audio lists as running
/// input. It also times the switch a key press pays, counts the audio lost
/// across it, and checks the speaking speed survives the switching.
///
/// It opens the microphone for about twenty seconds and plays nothing.
/// Not to be run beside a Memoe that is mid-turn: two graphs on one
/// microphone measure each other.
@MainActor
enum MicProbe {

    /// The most a press may wait before anything is heard. With voice
    /// processing kept set up it was 164–190 ms (2026-11-16). What may be
    /// lost after that is `MicProcessing.bridgedLossAllowed`.
    private static let slowestFirstAudioMs: Double = 250
    /// The most another app may wait for the microphone to be given back
    /// when it opens it under a kept voice processing: the listener, then
    /// 112–116 ms to let it go (2026-11-30).
    private static let slowestGiveBackMs: Double = 500

    static func run() async -> Int32 {
        setvbuf(stdout, nil, _IONBF, 0)
        let pipeline = AudioPipeline(sink: { _ in })
        let fe = AudioFrontEnd(pipeline: pipeline)
        var failures: [String] = []
        let wantSpeed: Float = 1.5
        fe.setSpeakingSpeed(Double(wantSpeed))

        report("before", fe)
        // The mode every other app gets. Anything but this while Moe is idle
        // is Moe changing their microphone, running or not.
        let untouched = AudioFrontEnd.defaultInputShape()
        if untouched == nil { failures.append("the microphone's channels could not be read") }
        func checkGivenBack(_ when: String) {
            let now = AudioFrontEnd.defaultInputShape()
            if now != untouched {
                failures.append("\(when): the microphone is \(now.map(\.description) ?? "unknown"), it was \(untouched.map(\.description) ?? "unknown")")
            }
        }

        // Idle, microphone wanted: what standby and the minute after a
        // turn look like.
        do { try fe.start() } catch {
            print("the microphone would not open: \(error.localizedDescription)")
            return 2
        }
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        report("idle, microphone open", fe)
        if fe.source == .processed { failures.append("idle with voice processing running") }
        checkGivenBack("idle, microphone open")

        // Is anyone else on the microphone? With nobody, voice processing is
        // kept set up after a turn; with somebody it must be given back.
        // Asked at every step, not once: an app can arrive in the middle of a
        // run (Chrome did on 2026-12-02, and a run that had asked once failed
        // Moe for giving the microphone back to it).
        func alone() -> Bool { MicProcessing.mayKeepSetUp(others: MicNeighbours.otherPaths()) }
        print("others on the microphone: \(alone() ? "none but macOS's own" : "an app — nothing may be kept")")
        var everBeside = false

        var latencies: [Double] = []
        for round in 1...3 {
            // A press while the plain microphone is open. The first sets
            // voice processing up; the others find it kept, if it may be.
            let kept = fe.voiceProcessingKept
            let lost = await measureLoss(fe) {
                fe.lastProcessedReadyMs = nil
                fe.setTurn(true)
                _ = await waitFor(seconds: 3) { fe.lastProcessedReadyMs != nil }
            }
            if let ms = fe.lastProcessedReadyMs {
                latencies.append(ms)
            } else if fe.echoCancellationActive {
                failures.append("turn \(round): voice processing never delivered")
            }
            if kept {
                // Nothing to set up, so nothing to lose: the same bound a
                // press had when it was always kept (164–190 ms, 2026-11-16).
                if lost > Self.slowestFirstAudioMs {
                    failures.append(String(format: "turn %d: %.0f ms of audio lost with voice processing kept", round, lost))
                }
                if let ms = fe.lastProcessedReadyMs, ms > Self.slowestFirstAudioMs {
                    failures.append(String(format: "turn %d: %.0f ms to processed audio with voice processing kept", round, ms))
                }
            } else if !MicProcessing.bridgedLossAllowed(lostMs: lost, switchMs: fe.lastProcessedReadyMs) {
                failures.append(String(format: "turn %d: %.0f ms of audio lost at the start", round, lost))
            }
            report("turn \(round): during", fe)
            if fe.source != .processed && fe.echoCancellationActive { failures.append("turn \(round) is not processed") }
            print(String(format: "    %@: %@; audio lost across it: %.0f ms",
                         kept ? "voice processing was kept" : "voice processing set up",
                         fe.lastProcessedReadyMs.map { String(format: "%.0f ms to its first buffer", $0) } ?? "never", lost))

            let lostBack = await measureLoss(fe) {
                fe.setTurn(false)
                // Closed for a moment on the way back to plain.
                _ = await waitFor(seconds: 4) { fe.source == .plain }
            }
            report("turn \(round): after", fe)
            if fe.source != .plain { failures.append("turn \(round) did not go back to the plain microphone") }
            let aloneNow = alone()
            if !aloneNow { everBeside = true }
            if aloneNow, fe.echoCancellationActive {
                if !fe.voiceProcessingKept { failures.append("turn \(round): alone on the microphone, and voice processing was not kept") }
            } else {
                if fe.voiceProcessingKept { failures.append("turn \(round): voice processing kept with an app on the microphone") }
                checkGivenBack("turn \(round): after")
            }
            print(String(format: "    back to plain%@; audio lost across it: %.0f ms", fe.voiceProcessingKept ? " (voice processing kept)" : "", lostBack))
        }

        // Another app opens the microphone while voice processing is kept:
        // it must get the microphone as it is without Moe, and quickly.
        if fe.voiceProcessingKept {
            let neighbour = Neighbour()
            if let opened = await neighbour.open(seconds: 30) {
                var backMs: Double?
                while ProcessInfo.processInfo.systemUptime - opened < 3 {
                    if AudioFrontEnd.defaultInputShape() == untouched, !fe.voiceProcessingKept {
                        backMs = (ProcessInfo.processInfo.systemUptime - opened) * 1000
                        break
                    }
                    try? await Task.sleep(nanoseconds: 5_000_000)
                }
                if let backMs {
                    print(String(format: "another app opened the microphone: it was given back %.0f ms later", backMs))
                    if backMs > Self.slowestGiveBackMs {
                        failures.append(String(format: "another app waited %.0f ms for the microphone", backMs))
                    }
                } else {
                    failures.append("another app opened the microphone and it was not given back within 3 s")
                }
                // Moe is still listening beside it.
                _ = await waitFor(seconds: 4) { fe.source == .plain }
                try? await Task.sleep(nanoseconds: 500_000_000)
                report("beside another app", fe)
                if fe.source != .plain { failures.append("beside another app Moe's plain microphone did not come back") }
                checkGivenBack("beside another app")

                // A turn beside it sets voice processing up, and gives the
                // microphone back afterwards instead of keeping it.
                fe.lastProcessedReadyMs = nil
                fe.setTurn(true)
                _ = await waitFor(seconds: 3) { fe.lastProcessedReadyMs != nil }
                fe.setTurn(false)
                _ = await waitFor(seconds: 4) { fe.source == .plain }
                try? await Task.sleep(nanoseconds: 300_000_000)
                report("after a turn beside another app", fe)
                if fe.voiceProcessingKept { failures.append("voice processing kept after a turn with another app on the microphone") }
                checkGivenBack("after a turn beside another app")
                // It must have been there throughout, or the last check
                // proved nothing.
                if !MicNeighbours.others().contains(where: { !MicProcessing.isSystemService(path: ProcessList.path(forPID: $0.pid)) }) {
                    failures.append("the stand-in left the microphone before the checks beside it were done")
                }
                neighbour.stop()
                let heard = await neighbour.close()
                print("    the other app: \(heard)")
                if !heard.contains("still hearing") { failures.append("the other app stopped hearing the microphone: \(heard)") }
            } else {
                failures.append("the stand-in for another app would not open the microphone")
            }
        }

        // The press from cold: the graph down, as it is a minute after the
        // last turn. Measured to the first buffer of any kind, which is when
        // the press starts being heard. Twice: the first finds whatever the
        // steps above left, the second what the first one's end kept.
        for press in ["cold press", "second cold press"] {
        fe.stop()
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        report("graph down", fe)
        if fe.source != .none { failures.append("graph down but a microphone is open") }
        if !fe.voiceProcessingKept { checkGivenBack("graph down") }
        if !alone() { everBeside = true }
        if alone(), fe.echoCancellationActive, !fe.voiceProcessingKept, press != "cold press" {
            failures.append("\(press): alone on the microphone, and voice processing was not kept")
        }
        let coldKept = fe.voiceProcessingKept
        let before = fe.ringWritten
        let written = fe.ringCounter
        let t0 = ProcessInfo.processInfo.systemUptime
        // On its own thread. `start()` blocks this one while it sets voice
        // processing up, so polling here reported how long that took
        // (399 ms, 2026-12-01) and not when audio arrived.
        let firstAudio = Task.detached(priority: .userInitiated) { () -> Double? in
            while ProcessInfo.processInfo.systemUptime - t0 < 4 {
                if written() > before { return (ProcessInfo.processInfo.systemUptime - t0) * 1000 }
                usleep(1000)
            }
            return nil
        }
        fe.lastProcessedReadyMs = nil
        fe.setTurn(true)
        do { try fe.start() } catch { failures.append("\(press) would not start: \(error)") }
        let blockedMs = (ProcessInfo.processInfo.systemUptime - t0) * 1000
        let first = await firstAudio.value
        let heard = first != nil
        let firstAudioMs = first ?? 0
        if !heard {
            failures.append("\(press): nothing was heard")
        } else if firstAudioMs > Self.slowestFirstAudioMs {
            failures.append(String(format: "%@: first audio after %.0f ms", press, firstAudioMs))
        }
        if !(await waitFor(seconds: 3) { fe.lastProcessedReadyMs != nil }), fe.echoCancellationActive {
            failures.append("\(press): voice processing never delivered")
        }
        // Everything missing since the press, so an early first buffer
        // can't hide a hole after it.
        try? await Task.sleep(nanoseconds: 700_000_000)
        let coldElapsed = ProcessInfo.processInfo.systemUptime - t0
        let coldLost = max(0, coldElapsed - Double(written() - before) / fe.ringRate) * 1000
        print(String(format: "%@ (voice processing %@): start() took %.0f ms; %.0f ms of audio missing since the press",
                     press, coldKept ? "kept" : "set up", blockedMs, coldLost))
        if heard, coldKept ? coldLost > Self.slowestFirstAudioMs
            : !MicProcessing.bridgedLossAllowed(lostMs: coldLost, switchMs: fe.lastProcessedReadyMs) {
            failures.append(String(format: "%@: %.0f ms of audio missing", press, coldLost))
        }
        report(press, fe)
        print(String(format: "    first captured audio %@ after the press", heard ? String(format: "%.0f ms", firstAudioMs) : "NEVER"))
        fe.setTurn(false)
        _ = await waitFor(seconds: 4) { fe.source != .processed }
        }
        fe.stop()
        try? await Task.sleep(nanoseconds: 500_000_000)

        if fe.speakingSpeedNow != wantSpeed {
            failures.append("speaking speed went from \(wantSpeed) to \(fe.speakingSpeedNow) across the switching")
        }
        print("speaking speed after every switch: \(fe.speakingSpeedNow)× (set \(wantSpeed)×)")
        if !latencies.isEmpty {
            print(String(format: "press → first processed buffer, plain mic open: %@ ms",
                         latencies.map { String(format: "%.0f", $0) }.joined(separator: ", ")))
        }
        report("after", fe)
        if fe.voiceProcessingKept {
            if !alone() { failures.append("voice processing kept at the end with an app on the microphone") }
        } else {
            checkGivenBack("after")
        }

        if everBeside {
            print("an app was on the microphone during this run: what it shows is Moe beside another app, not Moe alone")
        }
        if failures.isEmpty { print("PASS"); return 0 }
        for f in failures { print("FAIL: \(f)") }
        return 1
    }

    /// Run `body` and count the microphone audio that did not reach the
    /// ring across it: the time that passed, less the samples written.
    private static func measureLoss(_ fe: AudioFrontEnd, _ body: () async -> Void) async -> Double {
        try? await Task.sleep(nanoseconds: 300_000_000)
        let rate = fe.ringRate
        let w0 = fe.ringWritten
        let t0 = ProcessInfo.processInfo.systemUptime
        // The longest stretch with nothing written, sampled every 2 ms
        // alongside `body`: where the loss is, not just how much.
        // Off the main thread, which setting voice processing up blocks: on
        // it this reported the block (1558 ms, 2026-12-02), not the hole.
        let written = fe.ringCounter
        let watcher = Task.detached(priority: .userInitiated) { () -> (Double, Double) in
            var last = written(), lastAt = ProcessInfo.processInfo.systemUptime, worst = 0.0, worstAt = 0.0
            while !Task.isCancelled {
                usleep(2000)
                let now = ProcessInfo.processInfo.systemUptime, w = written()
                if w != last { last = w; lastAt = now } else if now - lastAt > worst { worst = now - lastAt; worstAt = lastAt - t0 }
            }
            return (worst * 1000, worstAt * 1000)
        }
        await body()
        try? await Task.sleep(nanoseconds: 700_000_000)
        watcher.cancel()
        let (stall, at) = await watcher.value
        print(String(format: "    longest stall %.0f ms, starting %.0f ms after the ask", stall, at))
        let w1 = fe.ringWritten
        let t1 = ProcessInfo.processInfo.systemUptime
        let missing = (t1 - t0) * rate - Double(w1 - w0)
        // One tap buffer either side is scheduling, not loss.
        return max(0, missing / rate * 1000)
    }

    private static func waitFor(seconds: Double, _ cond: () -> Bool) async -> Bool {
        let end = ProcessInfo.processInfo.systemUptime + seconds
        while ProcessInfo.processInfo.systemUptime < end {
            if cond() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return cond()
    }

    private static func report(_ label: String, _ fe: AudioFrontEnd) {
        let device = AudioFrontEnd.defaultInputShape()
        let me = getpid()
        let holders = ((try? ProcessList.all()) ?? []).filter(\.isRunningInput).map { p -> String in
            p.pid == me ? "this probe" : (p.bundleID.isEmpty ? "pid \(p.pid)" : p.bundleID)
        }
        print("\(label):")
        print("    Moe's microphone: \(fe.source)\(fe.source == .processed ? " — voice-processing unit RUNNING" : "")")
        print("    input node: \(fe.inputChannels.map { "\($0) ch" } ?? "closed"); device reports \(device.map { "\($0.channels) ch @ \(Int($0.sampleRate)) Hz" } ?? "unknown")")
        print("    running input: \(holders.isEmpty ? "nobody" : holders.joined(separator: ", "))")
    }
}

/// A stand-in for another app: this program again, as `--mic-hold`, reading
/// the microphone the way a call app does. Its program is not part of
/// macOS, so it counts as someone (`MicProcessing.mayKeepSetUp`).
@MainActor
private final class Neighbour {
    private let process = Process()
    private let out = Pipe()

    /// Starts it; the moment it says its reader is running, or nil.
    func open(seconds: Int) async -> Double? {
        guard let me = Bundle.main.executablePath else { return nil }
        process.executableURL = URL(fileURLWithPath: me)
        process.arguments = ["--mic-hold", "\(seconds)"]
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let handle = out.fileHandleForReading
        return await Task.detached { () -> Double? in
            let line = String(data: handle.availableData, encoding: .utf8) ?? ""
            return line.contains("open") ? ProcessInfo.processInfo.systemUptime : nil
        }.value
    }

    /// Enough: it reports and leaves.
    func stop() { process.interrupt() }

    /// Waits for it to finish and returns what it said it heard.
    func close() async -> String {
        let handle = out.fileHandleForReading
        let process = self.process
        return await Task.detached { () -> String in
            let rest = String(data: handle.readDataToEndOfFile(), encoding: .utf8) ?? ""
            process.waitUntilExit()
            return rest.trimmingCharacters(in: .whitespacesAndNewlines)
        }.value
    }
}

/// `Moe --mic-hold N`: read the microphone for N seconds as another app
/// would, straight off the device, and say whether it was still being heard
/// at the end. Keeps nothing.
enum MicHold {
    @MainActor static func run(seconds: Double) async -> Int32 {
        setvbuf(stdout, nil, _IONBF, 0)
        let ring = SampleRing(capacity: 48_000 * 2)
        let (_, wake) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        ring.prefer(SampleRing.bridgeSource)
        // Known to Core Audio well before it reads, as a call app is before
        // its call: what gives it away must be that it started reading, not
        // that it appeared.
        _ = AudioFrontEnd.defaultInputShape()
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        guard let reader = BridgeMic(ring: ring, wake: wake) else {
            print("could not open the microphone")
            return 1
        }
        print("open")
        var scratch = [Float](repeating: 0, count: ring.capacity)
        var longestGap = 0.0, lastAt = ProcessInfo.processInfo.systemUptime, last = ring.samplesWritten
        let start = lastAt
        var lastSecond = 0
        signal(SIGINT, SIG_IGN)
        let interrupted = Atomic<Bool>(false)
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        source.setEventHandler { interrupted.store(true, ordering: .relaxed) }
        source.resume()
        var recent: [(Double, Int)] = []
        while ProcessInfo.processInfo.systemUptime - start < seconds, !interrupted.load(ordering: .relaxed) {
            usleep(5000)
            _ = ring.read(into: &scratch)
            let now = ProcessInfo.processInfo.systemUptime, w = ring.samplesWritten
            if w != last {
                recent.append((now, w - last))
                last = w; lastAt = now
            } else {
                longestGap = max(longestGap, now - lastAt)
            }
        }
        let end = ProcessInfo.processInfo.systemUptime
        lastSecond = recent.filter { end - $0.0 < 1 }.reduce(0) { $0 + $1.1 }
        reader.stop()
        print(String(format: "%@ at the end (%d samples in its last second); longest silence %.0f ms",
                     lastSecond > 0 ? "still hearing" : "HEARD NOTHING", lastSecond, longestGap * 1000))
        return lastSecond > 0 ? 0 : 1
    }
}
