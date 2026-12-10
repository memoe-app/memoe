import Foundation
import Testing
@testable import MoeVoice

/// AssemblyAI's text-to-speech socket, against a fake socket. The server
/// frames below are the ones the live service sent this Mac on 2026-12-09
/// (`aai_tts_live.py`), with the audio shortened; the client frames are the
/// reference's (assemblyai.com/docs/tts/api-reference/websocket-api).
struct AssemblyAITtsSessionTests {

    // MARK: - Real frames

    static let begin = #"{"type":"Begin","id":"5f3c","expires_at":4102444800,"configuration":{"language":"english","sample_rate":24000,"encoding":"pcm_s16le","inactivity_timeout":120,"word_boundaries":false,"voice_id":"aai-percival","model":"assemblyai-tts-1-1"}}"#
    static func audio(_ samples: [Int16], flushId: Int) -> String {
        var data = Data()
        for s in samples { withUnsafeBytes(of: s.littleEndian) { data.append(contentsOf: $0) } }
        return #"{"type":"Audio","audio":"\#(data.base64EncodedString())","flush_id":\#(flushId)}"#
    }
    static func flushDone(_ id: Int) -> String {
        #"{"type":"FlushDone","flush_id":\#(id),"audio_duration_ms":5680}"#
    }
    static let cancelled = #"{"type":"Cancelled","audio_duration_seconds":0.4,"total_input_char_length":350}"#
    static let termination = #"{"type":"Termination","session_duration_seconds":1,"total_input_char_length":370,"audio_duration_seconds":13.76,"voice_expires_at":null}"#
    static let unauthorized = #"{"type":"Error","error_code":1008,"error":"Invalid or expired temporary token","error_type":"unauthorized","retryable":false,"param":null,"retry_after_seconds":null}"#

    // MARK: - A fake socket

    final class FakeSocket: InworldSocket, @unchecked Sendable {
        let url: URL
        private let lock = NSLock()
        private var _sent: [String] = []
        private var _closed = false
        private let feed: AsyncStream<String>.Continuation
        private var iterator: AsyncStream<String>.Iterator

        init(url: URL, first: String?) {
            self.url = url
            let (stream, continuation) = AsyncStream<String>.makeStream()
            feed = continuation
            iterator = stream.makeAsyncIterator()
            if let first { continuation.yield(first) }
        }
        var sent: [String] { lock.withLock { _sent } }
        var closed: Bool { lock.withLock { _closed } }
        struct Gone: Error {}
        func send(_ text: String) async throws { lock.withLock { _sent.append(text) } }
        func receive() async throws -> String {
            guard let next = await iterator.next() else { throw Gone() }
            return next
        }
        func close() { lock.withLock { _closed = true }; feed.finish() }
        func push(_ text: String) { feed.yield(text) }
        var types: [String] {
            sent.compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["type"] as? String }
        }
        var voiceId: String? {
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "voice_id" }?.value
        }
    }

    final class Factory: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var sockets: [FakeSocket] = []
        private(set) var minted = 0
        var firstFrame: String? = AssemblyAITtsSessionTests.begin
        /// Opens that never answer: the handshake ping of 2026-12-09.
        var hangOpens = 0
        private(set) var openAttempts = 0
        var credential: InworldCredentialSource {
            { [self] in
                lock.withLock { minted += 1 }
                return InworldCredential(
                    socketURL: URL(string: "wss://tts.us.assemblyai.com/v1/ws?model_id=assemblyai-tts-1-1&sample_rate=24000&encoding=pcm_s16le&token=t1")!,
                    token: "t1")
            }
        }
        var open: InworldSocketFactory {
            { [self] credential in
                let hang = lock.withLock { () -> Bool in
                    openAttempts += 1
                    guard hangOpens > 0 else { return false }
                    hangOpens -= 1
                    return true
                }
                if hang {
                    // Never answers, and ignores cancellation, as the real
                    // one did.
                    await withCheckedContinuation { (_: CheckedContinuation<Void, Never>) in }
                }
                let s = FakeSocket(url: credential.socketURL, first: lock.withLock { firstFrame })
                lock.withLock { sockets.append(s) }
                return s
            }
        }
        var last: FakeSocket { lock.withLock { sockets.last! } }
        func session(now: @escaping @Sendable () -> Date = { Date() },
                     openTimeout: TimeInterval = AssemblyAITtsSession.openTimeout) -> AssemblyAITtsSession {
            AssemblyAITtsSession(credentials: credential, openSocket: open, now: now, openTimeout: openTimeout)
        }
    }

    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var t = Date(timeIntervalSince1970: 1_765_296_000)
        var now: @Sendable () -> Date { { [self] in lock.withLock { t } } }
        func advance(_ s: TimeInterval) { lock.withLock { t = t.addingTimeInterval(s) } }
    }

    // MARK: - Encoding

    @Test func clientFramesAreTheReferencesShapes() throws {
        let generate = try #require(try JSONSerialization.jsonObject(
            with: Data(AssemblyAITtsWire.generate("Hi, thanks for calling. ").utf8)) as? [String: Any])
        #expect(generate.count == 2)
        #expect(generate["type"] as? String == "Generate")
        #expect(generate["text"] as? String == "Hi, thanks for calling. ")
        for (frame, type) in [(AssemblyAITtsWire.flush, "Flush"), (AssemblyAITtsWire.cancel, "Cancel"),
                              (AssemblyAITtsWire.terminate, "Terminate")] {
            let object = try #require(try JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: Any])
            #expect(object.count == 1 && object["type"] as? String == type)
        }
    }

    @Test func theVoiceGoesInTheQueryBesideTheEdgesToken() throws {
        let base = URL(string: "wss://tts.us.assemblyai.com/v1/ws?model_id=assemblyai-tts-1-1&token=abc&voice_id=old")!
        let url = AssemblyAITtsWire.socketURL(base, voice: "aai-nancy")
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(items.filter { $0.name == "voice_id" }.map(\.value) == ["aai-nancy"])
        #expect(items.first { $0.name == "token" }?.value == "abc")
        #expect(items.first { $0.name == "model_id" }?.value == "assemblyai-tts-1-1")
        #expect(AssemblyAITtsWire.voice(forCloudVoice: "Clive") == "aai-cloyd")
        #expect(AssemblyAITtsWire.voice(forCloudVoice: "aai-kyla") == "aai-kyla")
        #expect(AssemblyAITtsWire.voice(forCloudVoice: "SomeoneNew") == AssemblyAITtsWire.defaultVoice)
    }

    // MARK: - The voices Settings offers

    /// AssemblyAI's English library list, every one of which rendered on
    /// 2026-12-09. A slug the server does not know would be no voice at all.
    @Test func theLibraryListIsAssemblyAIsWholeEnglishList() {
        let ids = AssemblyAITtsWire.voices.map(\.id)
        #expect(ids.count == 23)
        #expect(Set(ids).count == ids.count, "a voice is listed twice")
        #expect(ids.allSatisfy { $0.hasPrefix("aai-") && $0 == $0.lowercased() })
        #expect(ids.contains("aai-kyla"), "AssemblyAI's own English default is missing")
        #expect(ids.contains(AssemblyAITtsWire.defaultVoice))
        let percival = AssemblyAITtsWire.voices.first { $0.id == "aai-percival" }
        #expect(percival?.label == "Percival — British male, older, resonant")
    }

    /// Kokoro stands in when the cloud cannot speak, as the same kind of
    /// person: sex kept, British or American kept.
    @Test func eachVoicesLocalTwinKeepsSexAndAccent() {
        let bundled: Set<String> = ["bm_george", "bf_emma", "am_michael", "af_heart"]
        for v in AssemblyAITtsWire.voices {
            #expect(bundled.contains(v.localTwin), "\(v.id) has no bundled twin")
            #expect(v.localTwin.dropFirst().hasPrefix(v.male ? "m" : "f"), "\(v.id) changes sex")
        }
        #expect(AssemblyAITtsWire.voices.first { $0.id == "aai-nancy" }?.localTwin == "bf_emma")
        #expect(AssemblyAITtsWire.voices.first { $0.id == "aai-peter" }?.localTwin == "am_michael")
    }

    /// One saved Premium voice, two vendors: each speaks a voice it has.
    @Test func aSavedVoiceFromTheOtherVendorSpeaksAsThisVendorsDefault() {
        #expect(InworldWire.voice(forCloudVoice: "aai-kyla") == "Clive")
        #expect(InworldWire.voice(forCloudVoice: "Ashley") == "Ashley")
        #expect(AssemblyAITtsWire.voice(forCloudVoice: "Ashley") == "aai-cloyd")
        #expect(AssemblyAITtsWire.voice(forCloudVoice: "aai-sara") == "aai-sara")
    }

    @Test func anInworldSocketNeverCreatesAContextWithAnAssemblyAIVoice() async throws {
        let factory = Factory()
        factory.firstFrame = nil
        let session = InworldSession(credentials: factory.credential, openSocket: factory.open)
        _ = try await session.stream("Hello.", voice: "aai-kyla")
        let create = factory.last.sent.compactMap {
            (try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])?["create"] as? [String: Any]
        }.first
        #expect(create?["voice_id"] as? String == "Clive")
    }

    /// The chosen voice is the one the socket opens with.
    @Test func theChosenVoiceIsTheOneSpoken() async throws {
        let factory = Factory()
        _ = try await factory.session().stream("Hello.", voice: "aai-kyla")
        #expect(factory.last.voiceId == "aai-kyla")
    }

    // MARK: - Decoding

    @Test func serverFramesParse() {
        #expect(AssemblyAITtsWire.parse(Self.begin) == .begin(expiresAt: Date(timeIntervalSince1970: 4_102_444_800)))
        guard case .audio(let id, let pcm) = AssemblyAITtsWire.parse(Self.audio([0, 16384, -32768], flushId: 3)) else {
            Issue.record("not audio"); return
        }
        #expect(id == 3)
        #expect(InworldWire.pcm16ToFloats(pcm) == [0, 0.5, -1])
        #expect(AssemblyAITtsWire.parse(Self.flushDone(5)) == .flushDone(flushId: 5))
        #expect(AssemblyAITtsWire.parse(Self.cancelled) == .cancelled)
        #expect(AssemblyAITtsWire.parse(Self.unauthorized) == .error("1008: Invalid or expired temporary token"))
        #expect(AssemblyAITtsWire.parse(Self.termination) == .other)
        #expect(AssemblyAITtsWire.parse(#"{"type":"WordBoundaries","flush_id":0,"audio_start_ms":0,"words":[]}"#) == .other)
        #expect(AssemblyAITtsWire.parse("not json") == .other)
    }

    // MARK: - The session

    @Test func aPassageIsGenerateThenFlushAndEndsOnItsFlushDone() async throws {
        let factory = Factory()
        let session = factory.session()
        let stream = try await session.stream("Hello.", voice: "Clive")
        let socket = factory.last
        #expect(socket.types == ["Generate", "Flush"])
        #expect(socket.voiceId == "aai-cloyd")
        var it = stream.makeAsyncIterator()
        socket.push(Self.audio([16384, -16384], flushId: 0))
        #expect(try await it.next() == [0.5, -0.5])
        socket.push(Self.audio([0], flushId: 0))
        socket.push(Self.flushDone(0))
        #expect(try await it.next() == [0])
        #expect(try await it.next() == nil)
        #expect(factory.minted == 1)
    }

    /// Measured 2026-12-09: after a cancelled flush 3, three of its Audio
    /// frames arrived before `Cancelled`, and the next flush was 5, not 4.
    @Test func aCancelDropsTheCancelledAudioAndTheNextFlushIdIsNotAssumed() async throws {
        let factory = Factory()
        let session = factory.session()
        let first = try await session.stream("A long passage.", voice: "Clive")
        let socket = factory.last
        var it1 = first.makeAsyncIterator()
        socket.push(Self.audio([16384], flushId: 3))
        #expect(try await it1.next() == [0.5])
        #expect(await session.cancel() != nil)
        #expect(socket.types == ["Generate", "Flush", "Cancel"])
        #expect(try await it1.next() == nil)

        let second = try await session.stream("Okay, I'm listening.", voice: "Clive")
        var it2 = second.makeAsyncIterator()
        // The cancelled request's tail, then the ack, then the new one as flush 5.
        socket.push(Self.audio([1000], flushId: 3))
        socket.push(Self.audio([1000], flushId: 3))
        socket.push(Self.flushDone(3))
        socket.push(Self.cancelled)
        socket.push(Self.audio([-16384], flushId: 5))
        socket.push(Self.flushDone(5))
        #expect(try await it2.next() == [-0.5])
        #expect(try await it2.next() == nil)
        #expect(factory.sockets.count == 1, "a barge-in must not cost a reconnect")
    }

    /// `body`'s answer, or nil if it has not answered in `seconds` — so a
    /// hang fails the test instead of hanging the suite.
    static func within<T: Sendable>(_ seconds: Double,
                                    _ body: @escaping @Sendable () async throws -> T) async -> Result<T, Error>? {
        let box = OneShot()
        return await withCheckedContinuation { (c: CheckedContinuation<Result<T, Error>?, Never>) in
            Task {
                let r: Result<T, Error>
                do { r = .success(try await body()) } catch { r = .failure(error) }
                if box.claim() { c.resume(returning: r) }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if box.claim() { c.resume(returning: nil) }
            }
        }
    }

    /// 2026-12-09, the owner's Mac: one connect never answered, and every
    /// sentence after it for twenty minutes waited on that same connect,
    /// stalled at 3 s and fell to the local voice. A connect is bounded, and
    /// the render after a failed one opens afresh.
    @Test func aConnectThatNeverAnswersGivesUpAndTheNextRenderOpensAfresh() async throws {
        let factory = Factory()
        factory.hangOpens = 2
        let session = factory.session(openTimeout: 0.2)
        let failed = await Self.within(3) { _ = try await session.stream("Hello.", voice: "Clive") }
        let outcome = try #require(failed, "the render waited on a connect that never answers")
        #expect(throws: InworldError.self) { try outcome.get() }
        #expect(factory.openAttempts == 2, "two tries, each bounded")

        let next = await Self.within(3) { try await session.stream("Still there?", voice: "Clive") }
        let stream = try #require(next, "the next render joined the dead connect").get()
        #expect(factory.last.types == ["Generate", "Flush"])
        var it = stream.makeAsyncIterator()
        factory.last.push(Self.audio([16384], flushId: 0))
        factory.last.push(Self.flushDone(0))
        #expect(try await it.next() == [0.5])
        #expect(try await it.next() == nil)
    }

    /// The same day's exact sequence: the stall guard gives up on a render
    /// whose connect is hanging, drops its stream and calls `close()`; the
    /// next sentence must not inherit the hang.
    @Test func aRenderAbandonedMidConnectDoesNotWedgeTheNext() async throws {
        let factory = Factory()
        factory.hangOpens = 2
        let session = factory.session(openTimeout: 0.3)
        let abandoned = Task { _ = try? await session.stream("First reply.", voice: "Clive") }
        try await Task.sleep(nanoseconds: 50_000_000)
        abandoned.cancel()
        await session.close()
        let next = await Self.within(3) { try await session.stream("Second reply.", voice: "Clive") }
        let stream = try #require(next, "every later render waited on the abandoned connect").get()
        var it = stream.makeAsyncIterator()
        factory.last.push(Self.audio([-16384], flushId: 0))
        factory.last.push(Self.flushDone(0))
        #expect(try await it.next() == [-0.5])
        #expect(try await it.next() == nil)
    }

    @Test func aRefusedTokenIsNotASocket() async throws {
        let factory = Factory()
        factory.firstFrame = Self.unauthorized
        let session = factory.session()
        await #expect(throws: InworldError.self) { try await session.connect() }
        #expect(factory.sockets.count == 2, "two tries, each with a fresh credential")
        #expect(factory.minted == 2)
        #expect(factory.sockets.allSatisfy { $0.closed })
        #expect(await session.isConnected == false)
    }

    @Test func anErrorMidRenderFailsTheRender() async throws {
        let factory = Factory()
        let session = factory.session()
        let stream = try await session.stream("Hello.", voice: "Clive")
        factory.last.push(#"{"type":"Error","error_code":3005,"error":"Text too long","error_type":"invalid_request","retryable":false}"#)
        var it = stream.makeAsyncIterator()
        await #expect(throws: InworldError.rejected("3005: Text too long")) { _ = try await it.next() }
    }

    @Test func textOverTheLimitIsSentInPiecesThatJoinToTheSameText() async throws {
        let word = "patient "
        let text = String(repeating: word, count: 600)   // 4,800 characters
        let pieces = AssemblyAITtsSession.pieces(of: text)
        #expect(pieces.count == 3)
        #expect(pieces.allSatisfy { $0.count <= AssemblyAITtsWire.maxGenerateCharacters })
        #expect(pieces.joined() == text)
        #expect(pieces.dropLast().allSatisfy { $0.hasSuffix(" ") }, "cut at a space")
        #expect(AssemblyAITtsSession.pieces(of: "Short.") == ["Short."])

        let factory = Factory()
        _ = try await factory.session().stream(text, voice: "Clive")
        #expect(factory.last.types == ["Generate", "Generate", "Generate", "Flush"])
    }

    @Test func aDifferentVoiceIsADifferentSocket() async throws {
        let factory = Factory()
        let session = factory.session()
        let s1 = try await session.stream("One.", voice: "aai-percival")
        factory.last.push(Self.flushDone(0))
        for try await _ in s1 {}
        _ = try await session.stream("Two.", voice: "aai-nancy")
        #expect(factory.sockets.count == 2)
        #expect(factory.sockets[0].closed)
        #expect(factory.last.voiceId == "aai-nancy")
    }

    /// The service closes an idle socket after 120 s (the most it allows), so
    /// a turn starting later than that gets a fresh one while the person talks.
    @Test func aTurnAfterTheIdleTimeoutReopensBeforeTheReply() async throws {
        let factory = Factory()
        let clock = Clock()
        let session = factory.session(now: clock.now)
        try await session.connect()
        #expect(try await session.prepareForTurn() == .warm)
        clock.advance(AssemblyAITtsSession.idleLimit + 1)
        #expect(try await session.prepareForTurn() == .reopened(idleSeconds: Int(AssemblyAITtsSession.idleLimit + 1)))
        #expect(factory.sockets.count == 2)
    }

    /// The session is capped (an hour, `Begin.expires_at`): within a minute
    /// of the cap it is replaced at turn start rather than cut mid-reply.
    @Test func aSessionNearItsCapIsReplacedAtTurnStart() async throws {
        let factory = Factory()
        let clock = Clock()
        let ends = Int(clock.now().timeIntervalSince1970) + 30
        factory.firstFrame = #"{"type":"Begin","id":"x","expires_at":\#(ends),"configuration":{}}"#
        let session = factory.session(now: clock.now)
        try await session.connect()
        factory.firstFrame = Self.begin
        guard case .reopened = try await session.prepareForTurn() else {
            Issue.record("a session 30 s from its cap was kept"); return
        }
        #expect(factory.sockets.count == 2)
        #expect(try await session.prepareForTurn() == .warm)
    }

    // MARK: - Choosing the vendor

    final class Mint: @unchecked Sendable {
        private let lock = NSLock()
        var vendors: [String]
        private(set) var count = 0
        init(_ vendors: [String]) { self.vendors = vendors }
        var source: CloudTtsRouter.Source {
            { [self] in
                let vendor = lock.withLock { () -> String in
                    count += 1
                    return vendors.count > 1 ? vendors.removeFirst() : vendors[0]
                }
                return .init(vendor: vendor, credential: InworldCredential(
                    socketURL: URL(string: "wss://\(vendor).invalid/tts?token=\(vendor)-\(count)")!,
                    token: "\(vendor)-\(count)"))
            }
        }
    }

    @Test func theFirstCredentialChoosesTheVendorAndIsTheOneUsed() async throws {
        let mint = Mint(["assemblyai"])
        let factory = Factory()
        let opened = OpenedLog()
        let router = CloudTtsRouter(mint: mint.source, make: { vendor, source in
            guard vendor == "assemblyai" else { return nil }
            return AssemblyAITtsSession(credentials: source, openSocket: { c in
                opened.add(c.token)
                return try await factory.open(c)
            })
        })
        try await router.connect()
        #expect(await router.vendor == "assemblyai")
        #expect(mint.count == 1, "finding out the vendor must not cost a second mint")
        #expect(opened.tokens == ["assemblyai-1"])
    }

    @Test func aVendorThisBuildDoesNotSpeakIsRefusedNotGuessed() async throws {
        let router = CloudTtsRouter(mint: Mint(["someone-else"]).source, make: { _, _ in nil })
        await #expect(throws: CloudTtsRouter.RouterError.unknownVendor("someone-else")) {
            try await router.connect()
        }
    }

    /// A BAA signed while Moe runs: the next credential names AssemblyAI. The
    /// Inworld session never opens with it; the AssemblyAI one does.
    @Test func aCredentialForTheOtherVendorSwitchesSessionsAndIsNeverMisused() async throws {
        let mint = Mint(["inworld", "assemblyai"])
        let factory = Factory()
        let inworldOpened = OpenedLog()
        let aaiOpened = OpenedLog()
        let router = CloudTtsRouter(mint: mint.source, make: { vendor, source in
            switch vendor {
            case "inworld":
                return InworldSession(credentials: source, openSocket: { c in
                    inworldOpened.add(c.token)
                    return try await factory.open(c)
                })
            case "assemblyai":
                return AssemblyAITtsSession(credentials: source, openSocket: { c in
                    aaiOpened.add(c.token)
                    return try await factory.open(c)
                })
            default: return nil
            }
        })
        try await router.connect()
        #expect(await router.vendor == "inworld")
        // The Inworld socket goes away; the next connect mints, gets AssemblyAI.
        await router.close()
        try await Task.sleep(nanoseconds: 50_000_000)
        _ = try await router.stream("Hello.", voice: "Clive")
        #expect(await router.vendor == "assemblyai")
        #expect(inworldOpened.tokens == ["inworld-1"])
        #expect(aaiOpened.tokens == ["assemblyai-2"])
        #expect(mint.count == 2)
    }

    final class OpenedLog: @unchecked Sendable {
        private let lock = NSLock()
        private var _tokens: [String] = []
        var tokens: [String] { lock.withLock { _tokens } }
        func add(_ t: String) { lock.withLock { _tokens.append(t) } }
    }
}
