import Foundation
import Testing
import MoeBrain
@testable import Moe

/// First hour, items 2 and 3 (2026-11-25): the browser Hermes drives is
/// fetched in the first session, not at the second launch, and a fetch that
/// fails is shown and can be tried again in the same session.
@MainActor
struct BrowserFetchTests {
    private let home = URL(fileURLWithPath: "/nonexistent/hermes")

    private func waitUntil(_ cond: @MainActor () -> Bool) async {
        for _ in 0..<200 where !cond() { try? await Task.sleep(nanoseconds: 10_000_000) }
    }

    @Test("no marker: nothing is fetched")
    func noMarkerNoFetch() {
        let f = BrowserFetch()
        f.pending = { _ in false }
        f.fetch = { _ in Issue.record("fetched with no marker"); return .inPlace }
        #expect(!f.startIfPending(home: home, why: "test"))
        #expect(f.phase == .idle)
    }

    @Test("a marker starts one download; a second ask while it runs starts none")
    func oneAtATime() async {
        let f = BrowserFetch()
        f.pending = { _ in true }
        let gate = DispatchSemaphore(value: 0)
        f.fetch = { _ in gate.wait(); return .inPlace }
        #expect(f.startIfPending(home: home, why: "launch"))
        #expect(f.phase == .downloading)
        #expect(!f.startIfPending(home: home, why: "seed landed"))
        gate.signal()
        await waitUntil { f.phase != .downloading }
        #expect(f.phase == .done)
    }

    /// The seed's done handler is the caller that makes the first session
    /// fetch: the launch check runs before the seed lands and sees no marker.
    @Test("the seed's done handler asks for the browser")
    func seedLandedFetches() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("Sources/Moe/AppDelegate.swift"), encoding: .utf8)
        let handler = try #require(source.components(separatedBy: "SeedInstall.shared.startIfNeeded {").dropFirst().first?
            .components(separatedBy: "\n        }").first)
        #expect(handler.contains("BrowserFetch.shared.startIfPending("))
    }

    // MARK: Item 3 — a failure is shown, retried in this session, and has Install

    @Test("a failed download is said, the app is told, and it tries once more by itself")
    func failureIsShownAndRetried() async {
        let f = BrowserFetch()
        f.pending = { _ in true }
        f.retryAfter = 0.05
        let calls = Counter()
        f.fetch = { _ in calls.bump() == 1 ? .failed : .inPlace }
        var told = 0
        f.onFailed = { told += 1 }
        f.startIfPending(home: home, why: "test")
        await waitUntil { f.phase != .downloading }
        #expect(f.phase == .failed(BrowserFetch.failedWords))
        #expect(told == 1)
        await waitUntil { f.phase == .done }
        #expect(f.phase == .done, "the in-session retry never ran")
        #expect(calls.value == 2)
    }

    @Test("the 30-minute timeout reads as taking too long, not as the network")
    func timeoutWords() {
        #expect(BrowserFetch.phase(after: .timedOut) == .failed(BrowserFetch.timedOutWords))
        #expect(BrowserFetch.phase(after: .inPlace) == .done)
    }

    @Test("the browser card has Install, except while it is already downloading")
    func cardHasInstall() throws {
        let fix = ToolFix(code: .browserMissing)
        guard case .installBrowser = PermissionGuide.forCode(.browserMissing) else {
            Issue.record("browser_missing is not answered with Install"); return
        }
        let card = try #require(FixOffer(fix, browser: BrowserFetch.failedWords))
        #expect(card.actionTitle == FixOffer.install)
        #expect(card.why == BrowserFetch.failedWords)
        let busy = try #require(FixOffer(fix, browser: BrowserFetch.downloading, browserDownloading: true))
        #expect(busy.actionTitle == nil)
        #expect(busy.why == BrowserFetch.downloading)
    }

    @Test("a failed download puts the card up outside any turn")
    func conductorShowsTheCard() throws {
        let (moe, _) = try FixCardConductorTests.make()
        moe.offerBrowserFix()
        let card = try #require(moe.fixOffers.first { $0.fix.code == .browserMissing })
        #expect(card.actionTitle == FixOffer.install)
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() -> Int { lock.lock(); defer { lock.unlock() }; n += 1; return n }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}
