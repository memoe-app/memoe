import Foundation
import Testing
@testable import MoeMeeting

@Suite struct MicDropoutCounting {

    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    /// Feed `seconds` of audio in 0.1 s buffers on time, sound or exact zero.
    private func feed(_ d: inout MicDropouts, _ clock: inout Double, seconds: Double,
                      zero: Bool = false, muted: Bool = false) {
        let n = 1_600
        let buffer = (0..<n).map { zero ? Float(0) : 0.01 * Float(sin(Double($0) * 0.3)) + 0.0001 }
        for _ in 0..<Int((seconds * 10).rounded()) {
            buffer.withUnsafeBufferPointer { d.feed($0, at: t0.addingTimeInterval(clock), muted: muted) }
            clock += 0.1
        }
    }

    @Test func aShortRunOfExactZerosIsADropout() {
        var d = MicDropouts(); var c = 0.0
        feed(&d, &c, seconds: 0.5, zero: true)        // the device starting: not one
        feed(&d, &c, seconds: 2)
        feed(&d, &c, seconds: 0.5, zero: true)        // a Bluetooth hiccup
        feed(&d, &c, seconds: 2)
        feed(&d, &c, seconds: 8, zero: true)          // headset mute pressed: a choice
        feed(&d, &c, seconds: 1)
        d.finish()
        #expect(d.count == 1)
        #expect(abs(d.seconds - 0.5) < 0.01)
    }

    @Test func aStallInDeliveryIsADropoutAndPausesAreNot() {
        var d = MicDropouts(); var c = 0.0
        feed(&d, &c, seconds: 1)
        c += 0.8                                       // nothing for 0.8 s
        feed(&d, &c, seconds: 1)
        feed(&d, &c, seconds: 1, zero: true, muted: true)   // off the record
        feed(&d, &c, seconds: 1)
        d.finish()
        #expect(d.count == 1)
        #expect(abs(d.seconds - 0.8) < 0.01)
        #expect(d.onlyStalls.count == 1)
    }

    @Test func withEchoCancellationOnlyStallsCount() {
        var d = MicDropouts(); var c = 0.0
        feed(&d, &c, seconds: 1)
        feed(&d, &c, seconds: 0.5, zero: true)        // suppressed while they talk
        feed(&d, &c, seconds: 1)
        d.finish()
        #expect(d.count == 1 && d.onlyStalls.count == 0)
    }

    @Test func itIsSaidOnlyWhenItMattered() {
        var d = MicDropouts(); var c = 0.0
        feed(&d, &c, seconds: 1)
        for _ in 0..<2 { feed(&d, &c, seconds: 0.3, zero: true); feed(&d, &c, seconds: 1) }
        d.finish()
        #expect(d.count == 2 && d.note(headset: true) == nil)
        feed(&d, &c, seconds: 0.3, zero: true); feed(&d, &c, seconds: 1); d.finish()
        let note = d.note(headset: true)
        #expect(note?.contains("3 times") == true)
        #expect(note?.contains("Wireless headsets") == true)
        #expect(d.note(headset: false)?.contains("Wireless") == false)
    }
}
