import Foundation

/// **The browser Hermes drives, fetched once Hermes is here** — one owner for
/// the ~330 MB download `scripts/fetch-hermes-browser.sh` does, so every
/// caller asks the same object and only one download ever runs.
///
/// Until 2026-11-25 the only caller was the launch check
/// (`HermesUpgrade.checkAtLaunch`), which on a downloaded copy's first launch
/// runs *before* the seed has laid Hermes down — so it found no marker,
/// fetched nothing, and the browser stayed missing for the whole first
/// session. The seed's done handler now asks too (`AppDelegate`).
@MainActor
final class BrowserFetch: ObservableObject {
    static let shared = BrowserFetch()

    enum Phase: Equatable {
        /// Nothing asked yet, or nothing to fetch.
        case idle
        case downloading
        /// In Hermes's tool store.
        case done
        /// It did not arrive: why, in a person's words.
        case failed(String)
    }

    /// The download's own answer.
    enum Outcome: Equatable, Sendable { case inPlace, failed, timedOut }

    @Published private(set) var phase: Phase = .idle

    /// The download itself. Off the main thread. A seam so a test never
    /// fetches 330 MB.
    nonisolated(unsafe) var fetch: @Sendable (URL) -> Outcome = { home in
        let run = HermesUpgrade.runBrowserFetch(home: home)
        return run.status == 0 ? .inPlace : (run.timedOut ? .timedOut : .failed)
    }
    /// Told when a download fails, on the main actor — the app puts the
    /// browser card up with Install on it (`Conductor.offerBrowserFix`).
    var onFailed: (@MainActor () -> Void)?
    /// How long after a failure the one automatic retry in this session
    /// waits. Until 2026-11-25 a failure, or the 30-minute timeout, reached
    /// only the log, and the next try was the next launch.
    var retryAfter: TimeInterval = 300
    /// The automatic retry has been used this session; Install still works.
    private var retried = false

    static let downloading = "Moe is downloading the browser it uses for web pages (about 330 MB). It'll be ready in a few minutes."
    static let failedWords = "Moe couldn't download the browser it uses for web pages. Check your internet connection, then press Install."
    static let timedOutWords = "Downloading the browser Moe uses for web pages took too long. Press Install to try again."
    static let missingWords = "The browser Moe uses for web pages isn't on this Mac yet. Install downloads it (about 330 MB)."

    static func phase(after outcome: Outcome) -> Phase {
        switch outcome {
        case .inPlace: return .done
        case .failed: return .failed(failedWords)
        case .timedOut: return .failed(timedOutWords)
        }
    }

    /// The Fix card's line for the browser, from where the download is.
    var cardLine: String {
        switch phase {
        case .downloading: return Self.downloading
        case .failed(let why): return why
        case .idle, .done: return Self.missingWords
        }
    }
    /// Whether the seed left `tools/.browser-pending` behind.
    nonisolated(unsafe) var pending: @Sendable (URL) -> Bool = { home in
        FileManager.default.fileExists(atPath: BrowserFetch.marker(home).path)
    }

    nonisolated static func marker(_ home: URL) -> URL {
        home.appendingPathComponent("tools/.browser-pending")
    }

    init() {}

    /// Starts the download when the marker says it is wanted and none is
    /// running. Returns whether one was started. `done` is told the result
    /// on the main actor.
    @discardableResult
    func startIfPending(home: URL, why: String, done: @escaping @MainActor (Bool) -> Void = { _ in }) -> Bool {
        guard phase != .downloading else { return false }
        guard pending(home) else { return false }
        return run(home: home, why: why, done: done)
    }

    /// Install on the browser card: fetch now, marker or not — the script
    /// answers at once when the browser is already in the store.
    @discardableResult
    func install(home: URL, done: @escaping @MainActor (Bool) -> Void = { _ in }) -> Bool {
        guard phase != .downloading else { return false }
        return run(home: home, why: "Install pressed", done: done)
    }

    private func run(home: URL, why: String, done: @escaping @MainActor (Bool) -> Void) -> Bool {
        phase = .downloading
        Log.write("hermes browser: fetching (\(why))")
        let fetch = self.fetch
        DispatchQueue.global(qos: .utility).async {
            let outcome = fetch(home)
            DispatchQueue.main.async { self.finished(outcome, home: home, done: done) }
        }
        return true
    }

    private func finished(_ outcome: Outcome, home: URL, done: @MainActor (Bool) -> Void) {
        phase = Self.phase(after: outcome)
        done(outcome == .inPlace)
        guard outcome != .inPlace else { return }
        onFailed?()
        // Once more in this session, by itself, a few minutes on: a Wi-Fi
        // drop on a first launch should not cost the browser until tomorrow.
        guard !retried else { return }
        retried = true
        DispatchQueue.main.asyncAfter(deadline: .now() + retryAfter) { [weak self] in
            guard let self, case .failed = self.phase else { return }
            self.startIfPending(home: home, why: "retrying in this session")
        }
    }
}
