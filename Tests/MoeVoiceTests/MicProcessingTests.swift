import Foundation
import Testing
@testable import MoeVoice

/// The owner's microphone, 2026-11-16: "my Mac's mic sounds worse because
/// of Memoe". It did. The talk path kept Apple's voice-processing unit
/// running for as long as its graph was up — the minute after every turn,
/// and all day in wake-word mode — and only *bypassed* it while idle. A
/// running unit holds the built-in microphone in its processed mode for
/// every process (a plain client fell ~30 dB beside one, measured
/// 2026-09-02), so calls, dictation apps and recorders all got the worse
/// microphone.
///
/// The rule now: processed only for a turn or while Moe's voice plays,
/// plain otherwise, and never processed when it is not available (a call
/// app on the microphone, the setting off, a device that refused it).
/// `AudioFrontEnd.bringUp` asks this, and `MicIdleWiringTests` pins that
/// it does.
struct MicProcessingTests {

    /// The bug itself: an open, idle microphone must be plain.
    @Test func anIdleOpenMicrophoneIsPlain() {
        #expect(MicProcessing.source(wanted: true, available: true, turn: false, playing: false) == .plain)
    }

    @Test func aTurnIsProcessed() {
        #expect(MicProcessing.source(wanted: true, available: true, turn: true, playing: false) == .processed)
    }

    /// Moe's voice coming out of the speakers needs the canceller even
    /// outside a turn state (an aside, the echo test, a cue), or the
    /// microphone hears Moe.
    @Test func playbackIsProcessed() {
        #expect(MicProcessing.source(wanted: true, available: true, turn: false, playing: true) == .processed)
    }

    /// A call app on the microphone wins over a turn: the call's far end
    /// would stop hearing the person (`CallApps`, as `MicCapture` does).
    @Test func neverProcessedWhenNotAvailable() {
        for turn in [false, true] {
            for playing in [false, true] {
                #expect(MicProcessing.source(wanted: true, available: false, turn: turn, playing: playing) == .plain)
            }
        }
    }

    @Test func nothingWantedIsClosed() {
        for available in [false, true] {
            for turn in [false, true] {
                for playing in [false, true] {
                    #expect(MicProcessing.source(wanted: false, available: available, turn: turn, playing: playing) == .none)
                }
            }
        }
    }

    /// Every idle voice state, with the canceller rule the app uses, comes
    /// out plain — in particular `standby`, where wake-word mode sits all
    /// day with the microphone open.
    @Test func everyIdleVoiceStateIsPlain() {
        for state in CancellerStatesTests.allStates {
            let turn: Bool
            switch state {
            case .off, .standby, .suspended: turn = false
            default: turn = true
            }
            let source = MicProcessing.source(wanted: true, available: true, turn: turn, playing: false)
            #expect(source == (turn ? .processed : .plain), "\(state) → \(source)")
        }
    }

    /// The first words of a turn are brought back up only where the raw mode
    /// made them quiet: a microphone with several channels of its own is not.
    @Test func theBridgeIsLouderOnlyInTheRawMode() {
        #expect(MicProcessing.bridgeGain(channelsAtStart: 1, channelsNow: 1) == 1)
        #expect(MicProcessing.bridgeGain(channelsAtStart: 2, channelsNow: 2) == 1)
        #expect(MicProcessing.bridgeGain(channelsAtStart: 2, channelsNow: 3) == 1)
        let db = 20 * log10(Double(MicProcessing.bridgeGain(channelsAtStart: 1, channelsNow: 3)))
        #expect(abs(db - 26) < 0.1)
    }

    /// Voice processing stays set up between turns only while nobody but
    /// macOS itself is on the microphone. `historicalaudiod` held it all
    /// day on the owner's Mac (2026-12-02); an app, or anything that cannot
    /// be placed, is someone.
    @Test func keptOnlyWhileNobodyElseIsListening() {
        #expect(MicProcessing.mayKeepSetUp(others: []))
        #expect(MicProcessing.mayKeepSetUp(others: ["/usr/libexec/historicalaudiod"]))
        #expect(MicProcessing.mayKeepSetUp(others: ["/System/Library/PrivateFrameworks/CoreSpeech.framework/corespeechd"]))
        #expect(!MicProcessing.mayKeepSetUp(others: ["/Applications/Telegram.app/Contents/MacOS/Telegram"]))
        #expect(!MicProcessing.mayKeepSetUp(others: ["/usr/libexec/historicalaudiod", "/Applications/Google Chrome.app/Contents/Frameworks/x/Helper"]))
        #expect(!MicProcessing.mayKeepSetUp(others: ["/System/Applications/FaceTime.app/Contents/MacOS/FaceTime"]))
        #expect(!MicProcessing.mayKeepSetUp(others: ["/usr/local/bin/ffmpeg"]))
        #expect(!MicProcessing.mayKeepSetUp(others: [nil]))
    }

    /// Kept five seconds, not twenty, while another app plays sound: kept,
    /// voice processing turns it down, and Apple's smallest ducking is still
    /// a dip (owner, 2026-12-19: YouTube "quieter and then louder" after
    /// every answer). macOS's own sounds do not count; an app, or a process
    /// that cannot be placed, does.
    @Test func keptBrieflyWhileAnotherAppPlaysSound() {
        #expect(MicProcessing.keepSeconds(playing: []) == 20)
        #expect(MicProcessing.keepSeconds(playing: ["/System/Library/CoreServices/SystemUIServer.app/Contents/MacOS/SystemUIServer"]) == 20)
        #expect(MicProcessing.keepSeconds(playing: ["/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"]) == 5)
        #expect(MicProcessing.keepSeconds(playing: ["/Applications/Spotify.app/Contents/MacOS/Spotify"]) == 5)
        #expect(MicProcessing.keepSeconds(playing: ["/usr/bin/afplay"]) == 5)
        #expect(MicProcessing.keepSeconds(playing: [nil]) == 5)
        let kept = Date(timeIntervalSince1970: 0)
        #expect(!MicProcessing.shouldLetGo(keptAt: kept, now: kept.addingTimeInterval(4.9), after: 5))
        #expect(MicProcessing.shouldLetGo(keptAt: kept, now: kept.addingTimeInterval(5), after: 5))
    }

    /// What the probe lets a turn lose at its start, against what was
    /// measured: with the bridge (2026-12-01, 12-02) and without it
    /// (2026-11-30, where the loss was most of the switch).
    @Test func aTurnMayLoseTheDevicesHoleAndNoMore() {
        for (lost, took) in [(110.0, 578.0), (201, 473), (195, 456), (368, 1575), (329, 1532),
                             (332, 1546), (264, 1157), (270, 1143), (265, 1151)] {
            #expect(MicProcessing.bridgedLossAllowed(lostMs: lost, switchMs: took), "\(lost) of \(took)")
        }
        for (lost, took) in [(616.0, 790.0), (512, 686), (616, 691)] {
            #expect(!MicProcessing.bridgedLossAllowed(lostMs: lost, switchMs: took), "\(lost) of \(took)")
        }
        // Most of a short switch is the bridge not hearing it.
        #expect(!MicProcessing.bridgedLossAllowed(lostMs: 400, switchMs: 500))
        // Never more than the device's own hole, however slow the switch.
        #expect(!MicProcessing.bridgedLossAllowed(lostMs: 451, switchMs: 3000))
        #expect(MicProcessing.bridgedLossAllowed(lostMs: 240, switchMs: nil))
        #expect(MicProcessing.bridgedLossAllowed(lostMs: 240, switchMs: 300))
    }

    /// The log says which one it is, in words the owner can grep for.
    @Test func theLogSaysWhichItIs() {
        #expect("\(MicProcessing.Source.plain)" == "voice processing off (idle)")
        #expect("\(MicProcessing.Source.processed)" == "voice processing on (turn)")
    }
}

@Suite struct KeptVoiceProcessingIsLetGo {
    /// Kept, voice processing keeps macOS turning other apps down; it is
    /// let go twenty seconds after a turn even with nobody else on the mic.
    @Test func itIsLetGoAfterTwentySeconds() {
        let kept = Date(timeIntervalSince1970: 1_000)
        #expect(MicProcessing.keepForSeconds == 20)
        #expect(!MicProcessing.shouldLetGo(keptAt: kept, now: kept.addingTimeInterval(5)))
        #expect(!MicProcessing.shouldLetGo(keptAt: kept, now: kept.addingTimeInterval(19.9)))
        #expect(MicProcessing.shouldLetGo(keptAt: kept, now: kept.addingTimeInterval(20)))
        #expect(MicProcessing.shouldLetGo(keptAt: kept, now: kept.addingTimeInterval(420)))
    }
}
