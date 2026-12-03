import CoreAudio
import Foundation
import MoeVoice

/// The microphone while voice processing is being set up for a turn.
///
/// Setting it up changes the device's mode, and an `AVAudioEngine` open on
/// the device hears nothing across that. A reader on the device itself keeps
/// going. Measured on the owner's MacBook Pro (macOS 27.2), 2026-12-01: its
/// one gap was 156 ms, where the first processed buffer took 403–688 ms.
///
/// In the changed mode channel 1 was 26 dB quieter (-42 to -68 dBFS, over
/// one run of someone talking), so it is brought back up (`MicProcessing`).
/// How well that stretch transcribes has not been measured.
///
/// Opened for a turn, closed once the processed microphone has taken the
/// ring over. It never runs while Moe is idle.
final class BridgeMic {
    private let device: AudioObjectID
    private var proc: AudioDeviceIOProcID?

    /// The I/O thread's own storage, kept alive by its block.
    private final class Scratch: @unchecked Sendable {
        let capacity = 16_384
        let samples: UnsafeMutablePointer<Float>
        init() {
            samples = .allocate(capacity: capacity)
            samples.initialize(repeating: 0, count: capacity)
        }
        deinit { samples.deallocate() }
    }

    /// Nil when the device cannot be read this way. The turn then starts
    /// without a bridge and hears nothing until the processed microphone.
    init?(ring: SampleRing, wake: AsyncStream<Void>.Continuation) {
        guard let device = Self.defaultInput(),
              let format = Self.format(of: device),
              format.mSampleRate > 0, format.mChannelsPerFrame > 0,
              format.mFormatID == kAudioFormatLinearPCM,
              format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              format.mBitsPerChannel == 32 else { return nil }
        self.device = device
        let rate = format.mSampleRate
        let channelsAtStart = Int(format.mChannelsPerFrame)
        let scratch = Scratch()
        var id: AudioDeviceIOProcID?
        // No queue: called on the device's I/O thread, so no locks, no
        // allocation and no logging in here.
        let made = AudioDeviceCreateIOProcIDWithBlock(&id, device, nil) { _, input, _, _, _ in
            let buffer = input.pointee.mBuffers
            let channels = Int(buffer.mNumberChannels)
            guard input.pointee.mNumberBuffers > 0, channels > 0, let data = buffer.mData else { return }
            let frames = min(Int(buffer.mDataByteSize) / (MemoryLayout<Float>.size * channels), scratch.capacity)
            guard frames > 0, ring.admit(SampleRing.bridgeSource, rate: rate) else { return }
            let source = data.assumingMemoryBound(to: Float.self)
            let gain = MicProcessing.bridgeGain(channelsAtStart: channelsAtStart, channelsNow: channels)
            for i in 0..<frames {
                scratch.samples[i] = max(-1, min(1, source[i * channels] * gain))
            }
            ring.write(scratch.samples, count: frames)
            wake.yield(())
        }
        guard made == noErr, let id else { return nil }
        guard AudioDeviceStart(device, id) == noErr else {
            AudioDeviceDestroyIOProcID(device, id)
            return nil
        }
        proc = id
    }

    func stop() {
        guard let proc else { return }
        AudioDeviceStop(device, proc)
        AudioDeviceDestroyIOProcID(device, proc)
        self.proc = nil
    }

    deinit { stop() }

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

    /// What the device's first input stream hands its readers.
    private static func format(of device: AudioObjectID) -> AudioStreamBasicDescription? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams,
                                                 mScope: kAudioObjectPropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr,
              size >= UInt32(MemoryLayout<AudioObjectID>.size) else { return nil }
        var streams = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &streams) == noErr,
              let stream = streams.first else { return nil }
        address = AudioObjectPropertyAddress(mSelector: kAudioStreamPropertyVirtualFormat,
                                             mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
        var format = AudioStreamBasicDescription()
        size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(stream, &address, 0, nil, &size, &format) == noErr else { return nil }
        return format
    }
}
