import Foundation
import Testing

/// The idle microphone fix of 2026-11-16, pinned where it is wired. The
/// audio graph needs a live device and is not built in tests, so these read
/// the source, and each one names the regression it catches. The rule is
/// tested in MoeVoice (`MicProcessingTests`); the behaviour on a real
/// microphone is `Moe --mic-probe`, which fails if an idle open microphone
/// runs voice processing.
///
/// Each of these goes red with the fix reverted (checked: AudioFrontEnd and
/// VoiceEngine put back to the bypass version, tests kept).
struct MicIdleWiringTests {

    private static func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        return try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }

    private static func slice(_ source: String, from start: String, to end: String) -> Substring? {
        guard let a = source.range(of: start) else { return nil }
        let rest = source[a.upperBound...]
        guard let b = rest.range(of: end) else { return nil }
        return rest[..<b.lowerBound]
    }

    /// Kept voice processing is let go on a clock, not only when another
    /// app arrives: while set up, macOS keeps every other app's sound turned
    /// down (2026-12-02, seven quiet minutes after one turn).
    @Test func keptVoiceProcessingIsLetGoOnAClock() throws {
        let fe = try Self.source("Sources/Moe/Voice/AudioFrontEnd.swift")
        let keep = try #require(Self.slice(fe, from: "private func closeMain(keep: Bool = false) {",
                                           to: "neighbours.unwatch()"))
        #expect(keep.contains("MicProcessing.keepForSeconds"), "kept voice processing has no let-go timer")
        #expect(keep.contains("self.closeMain()"), "the timer does not let it go")
        #expect(keep.contains("keptGeneration == generation"), "an old timer could close a newer keeping")
    }

    /// The bypass is gone. Bypassing leaves the unit running, and a running
    /// unit is what made every other app's microphone worse.
    @Test func idleIsNeverABypassedUnit() throws {
        let fe = try Self.source("Sources/Moe/Voice/AudioFrontEnd.swift")
        #expect(!fe.contains("kAUVoiceIOProperty_BypassVoiceProcessing"),
                "idle is a bypassed-but-running voice-processing unit again")
        let engine = try Self.source("Sources/Moe/Voice/VoiceEngine.swift")
        #expect(!engine.contains("setVoiceProcessingBypassed"))
    }

    /// The graph decides through the rule, and the plain microphone has no
    /// voice processing on it — ever.
    @Test func theGraphOpensWhatTheRuleSays() throws {
        let fe = try Self.source("Sources/Moe/Voice/AudioFrontEnd.swift")
        let bringUp = try #require(Self.slice(fe, from: "private func bringUp(forPlayback: Bool) throws {",
                                               to: "private func logGraphUp()"))
        #expect(bringUp.contains("MicProcessing.source("), "the graph no longer asks the rule")
        #expect(bringUp.contains("try startPlain()"), "an idle open microphone is not the plain one")
        let plain = try #require(Self.slice(fe, from: "private func startPlain() throws {", to: "private func stopPlain()"))
        #expect(!plain.contains("setVoiceProcessingEnabled"), "the plain microphone has voice processing on it")
        #expect(!plain.contains("outputNode"), "the plain engine touches the output")
    }

    /// An ended turn stops the processed engine (stopped, so the next turn
    /// starts fast), rather than leaving it running.
    @Test func anEndedTurnStopsTheUnit() throws {
        let fe = try Self.source("Sources/Moe/Voice/AudioFrontEnd.swift")
        let setTurn = try #require(Self.slice(fe, from: "func setTurn(_ on: Bool) {", to: "private func promote("))
        #expect(setTurn.contains("scheduleRelease()"))
        let demote = try #require(Self.slice(fe, from: "private func demote() async {",
                                              to: "/// Down and up again with the current voice-processing decision."))
        // Let go, unless nobody else is on the microphone — and that is
        // asked every time, never assumed.
        #expect(demote.components(separatedBy: "closeMain(keep: mayKeepSetUp())").count - 1 == 1,
                "an ended turn keeps voice processing without asking who is listening")
        #expect(!demote.contains("closeMain(keep: true)"))
        let release = try #require(Self.slice(fe, from: "private func scheduleRelease() {", to: "/// Processed → plain"))
        #expect(release.contains("self.playbackBusy()"), "the unit is released under Moe's voice")
    }

    /// With only the idle fuse holding the graph up, an ended turn closes the
    /// microphone before it can reach the switch to the plain one — where
    /// 58 of 65 silent spells of 2026-11-17 → 11-29 began — and never
    /// under Moe's voice.
    @Test func anEndedTurnWithNothingListeningClosesTheMicrophone() throws {
        let fe = try Self.source("Sources/Moe/Voice/AudioFrontEnd.swift")
        let demote = try #require(Self.slice(fe, from: "private func demote() async {",
                                              to: "/// Close the microphone and let voice processing go."))
        let close = try #require(demote.range(of: "rest()"), "an idle microphone is reopened plain again")
        let plain = try #require(demote.range(of: "try bringUp(forPlayback: false)"))
        #expect(demote.contains("guard resting, wantedUp, !externalInput, !graphUp"),
                "the plain microphone reopens over whatever happened while it was closed")
        #expect(close.lowerBound < plain.lowerBound)
        #expect(demote.contains("wanted: teardown == nil || playing"), "the close can cut a reply off")
        let rest = try #require(Self.slice(fe, from: "private func rest() {",
                                            to: "/// Down and up again with the current"))
        #expect(rest.contains("closeMain(keep: mayKeepSetUp())"))
        #expect(rest.contains("stopPlain()"))
    }

    /// 2026-11-30: a stopped engine with voice processing set up kept the
    /// built-in microphone in its raw mode for every app until Moe quit.
    ///
    /// 2026-12-02: letting it go after every turn cost each turn its first
    /// word, so it is kept — only while nobody else is on the microphone,
    /// and let go the moment anyone is.
    @Test func voiceProcessingIsKeptOnlyWhileNobodyElseIsListening() throws {
        let fe = try Self.source("Sources/Moe/Voice/AudioFrontEnd.swift")
        let close = try #require(Self.slice(fe, from: "private func closeMain(keep: Bool = false) {", to: "// MARK: - Capture watchdog"))
        #expect(close.contains("if voiceProcessingSetUp { renewEngine(.microphoneClosed) }"),
                "stopping leaves voice processing set up")
        let kept = try #require(Self.slice(String(close), from: "if keep, voiceProcessingSetUp, mainConfigured {", to: "neighbours.unwatch()"))
        #expect(kept.contains("neighbours.watch()"), "kept with nobody watching for another app")
        #expect(kept.contains("keptDevices = Self.defaultDevices()"))
        let takeDown = try #require(Self.slice(fe, from: "private func takeDown(", to: "private func closeMain(keep: Bool = false) {"))
        #expect(takeDown.contains("closeMain(keep: keep)"))
        // Kept by a turn's end and by the graph going down, and by nothing
        // else: a device change, a failed start and a silent tap let it go.
        #expect(fe.components(separatedBy: "mayKeepSetUp())").count - 1 == 2)
        #expect(!fe.contains("keep: true"))
        let may = try #require(Self.slice(String(takeDown), from: "private func mayKeepSetUp() -> Bool {", to: "private func letGoKept("))
        #expect(may.contains("MicProcessing.mayKeepSetUp(others: othersOnMicrophone())"), "kept without asking who is listening")
        // Kept twenty seconds while YouTube plays, it holds YouTube down that
        // long after Moe has finished (owner, 2026-12-19): the hold asks who
        // is playing, and the timer uses that answer.
        #expect(kept.contains("MicProcessing.keepSeconds(playing: othersPlayingSound())"), "kept as long while sound plays")
        #expect(kept.contains("try? await Task.sleep(for: .seconds(seconds))"))
        #expect(kept.contains("shouldLetGo(keptAt: keptAt, now: Date(), after: seconds)"))
        #expect(may.contains("echoCancellationActive"))
        let letGo = try #require(Self.slice(String(takeDown), from: "private func letGoKept(", to: "/// The main engine down"))
        #expect(letGo.contains("closeMain()"), "another app arrives and the microphone stays raw")
        #expect(fe.contains("neighbours.onArrival = { [weak self] in self?.letGoKept($0) }"), "nothing hears another app arrive")
        // The watch hears sound start, not only the microphone.
        let nb = try Self.source("Sources/Moe/Voice/MicNeighbours.swift")
        #expect(nb.contains("kAudioProcessPropertyIsRunningOutput"), "pressing play while kept waits for the backstop")
        #expect(nb.contains("onArrival?(.sound)"))
        let changed = try #require(Self.slice(fe, from: "private func deviceChanged() {", to: "/// The default input and output devices"))
        #expect(changed.contains("takeDown()"), "a device change keeps an engine set up for the old device")
        let bringUpKept = try #require(Self.slice(fe, from: "private func bringUp(forPlayback: Bool) throws {", to: "private func logGraphUp()"))
        #expect(bringUpKept.contains("if voiceProcessingKept, !echoCancellationActive || Self.defaultDevices() != keptDevices {"),
                "a call on the microphone starts the engine kept from before it")
        let renew = try #require(Self.slice(fe, from: "private func renewEngine(", to: "private func renewPlainEngine()"))
        let off = try #require(renew.range(of: "old.inputNode.setVoiceProcessingEnabled(false)"),
                               "the microphone waits for the old engine's last reference")
        let dropped = try #require(renew.range(of: "engine = AVAudioEngine()"))
        #expect(off.lowerBound < dropped.lowerBound)
        // Set up only on the way to a start, never to have it ready.
        #expect(fe.components(separatedBy: "configureMain()").count - 1 == 2, "something else sets the main engine up")
        let bringUp = try #require(Self.slice(fe, from: "private func bringUp(forPlayback: Bool) throws {",
                                               to: "private func logGraphUp()"))
        let wanted = try #require(bringUp.range(of: "if want == .processed || !echoCancellationActive {"))
        let configure = try #require(bringUp.range(of: "try configureMain()"))
        #expect(wanted.lowerBound < configure.lowerBound, "an idle microphone sets voice processing up")
        #expect(bringUp.contains("closeMain()"), "a failed start leaves voice processing set up")
        let prefer = try #require(bringUp.range(of: "ring.prefer(SampleRing.mainSource)"))
        let engineStart = try #require(bringUp.range(of: "try engine.start()"))
        #expect(configure.upperBound < prefer.lowerBound && prefer.upperBound < engineStart.lowerBound,
                "setting up can prefer the plain microphone, and a press from closed hears nothing")
    }

    /// Core Audio and AVAudioEngine both wait for the queue their notices
    /// are given, and the main thread waits for them when it stops a reader
    /// or lets an engine go. On the main queue that hung the probe twice on
    /// 2026-12-02, once each way.
    @Test func nothingFromCoreAudioIsDeliveredOnTheMainQueue() throws {
        for file in ["Sources/Moe/Voice/AudioFrontEnd.swift", "Sources/Moe/Voice/MicNeighbours.swift"] {
            let text = try Self.source(file)
            for line in text.components(separatedBy: "\n") where line.contains("AddPropertyListenerBlock(") {
                #expect(!line.contains(".main"), "\(file): \(line.trimmingCharacters(in: .whitespaces))")
            }
            #expect(!text.contains("queue: .main"), "\(file) has an engine's notice wait for the main thread")
        }
        let neighbours = try Self.source("Sources/Moe/Voice/MicNeighbours.swift")
        #expect(neighbours.components(separatedBy: "Self.notices) { [weak self] _, _ in").count - 1 == 4)   // the process list, the microphone, and each process's input and output
        // The scope Core Audio sends "running input" in is not the global one.
        #expect(neighbours.contains("mScope: kAudioObjectPropertyScopeWildcard"))
    }

    /// Setting voice processing up can stop an open plain engine, whose
    /// notice must not be taken for a device change in the middle of a turn.
    /// A turn is heard through the bridge meanwhile, and only meanwhile.
    @Test func settingUpClosesThePlainMicrophoneAndBridgesATurn() throws {
        let fe = try Self.source("Sources/Moe/Voice/AudioFrontEnd.swift")
        let configure = try #require(Self.slice(fe, from: "private func configureMain() throws {", to: "private func bringUp("))
        let bringUp = try #require(Self.slice(fe, from: "private func bringUp(forPlayback: Bool) throws {",
                                               to: "private func logGraphUp()"))
        let open = try #require(bringUp.range(of: "if turn, echoCancellationActive { openBridge() }"),
                                "the first words are lost")
        let setUp = try #require(bringUp.range(of: "try configureMain()"))
        #expect(open.upperBound < setUp.lowerBound, "the bridge opens after the slow part has begun")
        let close = try #require(configure.range(of: "stopPlain()"))
        let on = try #require(configure.range(of: "try input.setVoiceProcessingEnabled(true)"))
        #expect(close.lowerBound < on.lowerBound)
        #expect(!configure.contains("startPlain()"))
        let closeMain = try #require(Self.slice(fe, from: "private func closeMain(keep: Bool = false) {", to: "private func openBridge() {"))
        #expect(closeMain.components(separatedBy: "closeBridge()").count - 1 == 2, "the bridge holds the microphone after the turn")
        let ready = try #require(Self.slice(fe, from: "private func timeProcessedReady(", to: "private func noteProcessedReady("))
        #expect(ready.contains("self.bridge === opened { self.closeBridge() }"), "the bridge stays open for the whole turn")
    }

    /// A closed microphone stays closed across a device change, and the next
    /// start looks for a call before starting the engine left set up.
    @Test func aClosedMicrophoneIsOpenedOnlyByAStart() throws {
        let fe = try Self.source("Sources/Moe/Voice/AudioFrontEnd.swift")
        let changed = try #require(Self.slice(fe, from: "private func deviceChanged() {",
                                               to: "/// The default input and output devices"))
        #expect(changed.contains("guard wanted, !wasResting, !externalInput"),
                "plugging in headphones opens a microphone nothing asked for")
        let takeDown = try #require(Self.slice(fe, from: "private func takeDown(", to: "// MARK: - Capture watchdog"))
        #expect(!takeDown.contains("resting"), "the second notification of one change reopens it")
        let bringUp = try #require(Self.slice(fe, from: "private func bringUp(forPlayback: Bool) throws {",
                                               to: "private func logGraphUp()"))
        let call = try #require(bringUp.range(of: "decideVoiceProcessing()"),
                                "a press during a call starts voice processing without looking")
        let configure = try #require(bringUp.range(of: "try configureMain()"))
        let decide = try #require(Self.slice(fe, from: "private func decideVoiceProcessing() {",
                                              to: "private func configureMain() throws {"))
        #expect(decide.contains("callAppsOnMicrophone()"))
        #expect(call.lowerBound < configure.lowerBound)
    }

    /// The next silent microphone is explained in the log: whether the engine
    /// still ran, what the device read, and who else had it.
    @Test func aSilentMicrophoneSaysWhatWasTrue() throws {
        let fe = try Self.source("Sources/Moe/Voice/AudioFrontEnd.swift")
        let watch = try #require(Self.slice(fe, from: "private func watchCapture() {", to: "private func microphoneFacts()"))
        #expect(watch.components(separatedBy: "self.microphoneFacts()").count - 1 == 2)
        let facts = try #require(Self.slice(fe, from: "private func microphoneFacts() -> String {",
                                             to: "private func restartForSilence()"))
        for fact in ["open.isRunning", "defaultInputShape()", "mainConfigured", "isRunningInput"] {
            #expect(facts.contains(fact), "the log no longer says \(fact)")
        }
    }

    /// The voice states drive it, and a key press is a turn from the press.
    @Test func theVoiceStateDrivesIt() throws {
        let engine = try Self.source("Sources/Moe/Voice/VoiceEngine.swift")
        #expect(engine.contains("frontEnd.setTurn(Self.needsCanceller(machine.state))"))
        let warm = try #require(Self.slice(engine, from: "func warmHold() {", to: "func coolHold() {"))
        #expect(warm.contains("frontEnd.setTurn(true)"), "a press is heard plain until the hold is decided")
        let cool = try #require(Self.slice(engine, from: "func coolHold() {", to: "var isSpeaking"))
        #expect(cool.contains("frontEnd.setTurn(Self.needsCanceller(machine.state))"), "a tap leaves the unit running")
        let echo = try #require(Self.slice(engine, from: "func runEchoTest() async", to: "let phrase ="))
        #expect(echo.contains("frontEnd.setTurn(true)"), "the echo test measures the floor through the plain microphone")
    }

    /// Speaking speed (0e63a43f) survives the switching: the speed unit
    /// stays between the player and the mixer on every set-up, and a new
    /// engine gets the rate back. `--mic-probe` checks the rate after a
    /// round of real switches.
    @Test func speakingSpeedSurvivesTheSwitching() throws {
        let fe = try Self.source("Sources/Moe/Voice/AudioFrontEnd.swift")
        let configure = try #require(Self.slice(fe, from: "private func configureMain() throws {", to: "private func bringUp("))
        #expect(configure.contains("engine.connect(player, to: speed, format: playbackFormat)"))
        #expect(configure.contains("engine.connect(speed, to: engine.mainMixerNode, format: playbackFormat)"))
        let renew = try #require(Self.slice(fe, from: "private func renewEngine(", to: "private func renewPlainEngine()"))
        #expect(renew.contains("engine.attach(speed)"))
        #expect(renew.contains("speed.rate = speakingRate"), "a renewed engine speaks at 1× again")
        let set = try #require(Self.slice(fe, from: "func setSpeakingSpeed(_ rate: Double) {", to: "var speakingSpeedNow"))
        #expect(set.contains("speakingRate = "))
    }

    /// The live check exists and can fail: `--mic-probe` reports FAIL when
    /// an idle open microphone runs voice processing.
    @Test func theProbeExistsAndFailsOnAProcessedIdle() throws {
        let probe = try Self.source("Sources/Moe/Voice/MicProbe.swift")
        #expect(probe.contains("if fe.source == .processed { failures.append(\"idle with voice processing running\") }"))
        let main = try Self.source("Sources/Moe/main.swift")
        #expect(main.contains("args[1] == \"--mic-probe\""))
    }
}

