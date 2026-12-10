import Foundation
import Testing
@testable import Moe

/// The day-long "not retried" record keys on the Hermes this Memoe carries as
/// well as the two commits. On 2026-12-09 a build that never considered its
/// bundle failed 769e0c1 → a95b46d; the next build, which carried the a95b46d
/// seed, read "same commits, failed eight minutes ago" and sat out the day.
/// Text only: nothing here opens a file.
struct HermesUpgradeTriedTests {
    let head = String(repeating: "7", count: 40)
    let pin = String(repeating: "a", count: 40)
    let bundle = String(repeating: "a", count: 40)
    let other = String(repeating: "b", count: 40)
    let failedAt = ISO8601DateFormatter().date(from: "2026-12-09T11:47:16Z")!
    var soon: Date { failedAt.addingTimeInterval(8 * 60) }

    @Test func theSameBundleWaitsOutTheDay() {
        let rec = HermesUpgrade.triedRecord(head: head, pin: pin, bundle: bundle, at: failedAt)
        #expect(HermesUpgrade.triedRecordHolds(rec, head: head, pin: pin, bundle: bundle, now: soon) == "2026-12-09T11:47:16Z")
    }

    @Test func aDifferentBundleTriesAgain() {
        let rec = HermesUpgrade.triedRecord(head: head, pin: pin, bundle: other, at: failedAt)
        #expect(HermesUpgrade.triedRecordHolds(rec, head: head, pin: pin, bundle: bundle, now: soon) == nil)
    }

    @Test func aBuildWithNoBundleAfterOneWithOneTriesAgain() {
        let rec = HermesUpgrade.triedRecord(head: head, pin: pin, bundle: nil, at: failedAt)
        #expect(rec.contains(HermesUpgrade.noBundle))
        #expect(HermesUpgrade.triedRecordHolds(rec, head: head, pin: pin, bundle: bundle, now: soon) == nil)
        #expect(HermesUpgrade.triedRecordHolds(rec, head: head, pin: pin, bundle: nil, now: soon) != nil)
    }

    /// The exact record on the owner's Mac that held 0.3.26 back.
    @Test func aRecordFromBeforeTheBundleWasKeptNeverHoldsALaunchBack() {
        let legacy = "\(head) \(pin) 2026-12-09T11:47:16Z\n"
        #expect(HermesUpgrade.triedRecordHolds(legacy, head: head, pin: pin, bundle: bundle, now: soon) == nil)
    }

    @Test func otherCommitsOrADayLaterTryAgain() {
        let rec = HermesUpgrade.triedRecord(head: head, pin: pin, bundle: bundle, at: failedAt)
        #expect(HermesUpgrade.triedRecordHolds(rec, head: other, pin: pin, bundle: bundle, now: soon) == nil)
        #expect(HermesUpgrade.triedRecordHolds(rec, head: head, pin: other, bundle: bundle, now: soon) == nil)
        #expect(HermesUpgrade.triedRecordHolds(rec, head: head, pin: pin, bundle: bundle,
                                               now: failedAt.addingTimeInterval(HermesUpgrade.retryAfter + 1)) == nil)
    }
}
