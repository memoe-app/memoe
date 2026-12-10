import Foundation

/// The wire half of the cloud voice for an account with a BAA: AssemblyAI's
/// text-to-speech socket, as a state machine over the same abstract socket
/// `InworldSession` uses, so every rule is a test rather than a network call.
///
/// Shapes from AssemblyAI's WebSocket reference
/// (assemblyai.com/docs/tts/api-reference/websocket-api, read 2026-12-09),
/// and checked against the live service from this Mac the same day:
///
///     wss://tts.us.assemblyai.com/v1/ws?model_id=…&sample_rate=24000
///         &encoding=pcm_s16le&inactivity_timeout=120&token=…&voice_id=…
///     → {"type": "Generate", "text": …}     ≤ 2,000 characters
///     → {"type": "Flush"}                   ends one request
///     → {"type": "Cancel"}                  barge-in: stop, drop the rest
///     → {"type": "Terminate"}
///     ← {"type": "Begin", "id", "expires_at", "configuration": {…}}   always first
///     ← {"type": "Audio", "audio": <base64 PCM16 LE>, "flush_id": N}
///     ← {"type": "FlushDone", "flush_id": N, "audio_duration_ms": N}
///     ← {"type": "Cancelled", "audio_duration_seconds", "total_input_char_length"}
///     ← {"type": "Error", "error_code", "error", "error_type", "retryable", …}  always last
///
/// **Where it differs from Inworld, and what the session does about it.**
///
/// - *No contexts.* One socket is one stream of requests, each a `Generate`
///   then a `Flush`; its audio and its `FlushDone` carry a `flush_id`.
/// - *The voice is in the URL*, not in a message, so a different voice is a
///   different socket.
/// - *`flush_id` is not predictable after a cancel.* Measured 2026-12-09: three
///   flushes were 0, 1, 2; a fourth (3) was cancelled; the next was **5**. So
///   the session never computes an id. After a `Cancel` it drops every frame
///   until `Cancelled` — three `Audio` frames of the cancelled request arrived
///   in the 32 ms between them — and with one request in flight at a time,
///   the next `Audio` and `FlushDone` are the current render's.
/// - *It idles out after 120 s* (`inactivity_timeout`, the most allowed),
///   against Inworld's ten minutes, so `prepareForTurn` replaces a socket idle
///   past `idleLimit` while the person is still talking.
/// - *It is proven by `Begin`*, the first frame of every session, so opening
///   waits for it: a refused token answers `Error` and closes instead.
///
/// Measured from this Mac on 2026-12-09 (scratchpad, `aai_tts_live.py`):
/// token 106–276 ms, connect to `Begin` 141–327 ms, first audio 72 ms on a
/// fresh socket and 46–64 ms warm, 80 ms of audio per frame.

public enum AssemblyAITtsWire {

    /// The service's own ceiling on one `Generate`'s text.
    public static let maxGenerateCharacters = 2_000

    public static func generate(_ text: String) -> String {
        json(["type": "Generate", "text": text])
    }

    public static let flush = #"{"type":"Flush"}"#
    public static let cancel = #"{"type":"Cancel"}"#
    public static let terminate = #"{"type":"Terminate"}"#

    /// What the server said, reduced to what the session acts on.
    public enum Event: Equatable, Sendable {
        case begin(expiresAt: Date?)
        case audio(flushId: Int?, pcm: Data)
        case flushDone(flushId: Int?)
        case cancelled
        case error(String)
        /// `WordBoundaries`, `Termination`, and anything newer.
        case other
    }

    public static func parse(_ text: String) -> Event {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String
        else { return .other }
        switch type {
        case "Begin":
            let seconds = (object["expires_at"] as? NSNumber)?.doubleValue
            return .begin(expiresAt: seconds.map { Date(timeIntervalSince1970: $0) })
        case "Audio":
            let b64 = object["audio"] as? String ?? ""
            return .audio(flushId: (object["flush_id"] as? NSNumber)?.intValue,
                          pcm: Data(base64Encoded: b64) ?? Data())
        case "FlushDone":
            return .flushDone(flushId: (object["flush_id"] as? NSNumber)?.intValue)
        case "Cancelled":
            return .cancelled
        case "Error":
            // `error` is the sentence; `error_code`/`error_type` say which.
            // None of it is the text that was being spoken.
            let message = object["error"] as? String ?? "error"
            let code = object["error_code"].map { "\($0)" } ?? (object["error_type"] as? String ?? "")
            return .error(code.isEmpty ? message : "\(code): \(message)")
        default:
            return .other
        }
    }

    /// The edge's socket URL with this Mac's voice in it. The edge puts the
    /// model, the audio format and the token there; the voice is the Mac's to
    /// choose, as it is in Inworld's `create`. An empty voice leaves the
    /// service's default.
    public static func socketURL(_ base: URL, voice: String) -> URL {
        guard !voice.isEmpty,
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        else { return base }
        var items = (components.queryItems ?? []).filter { $0.name != "voice_id" }
        items.append(URLQueryItem(name: "voice_id", value: voice))
        components.queryItems = items
        return components.url ?? base
    }

    /// The voice to open a socket with. A voice the person chose from
    /// `voices` is used as it is; anything else — nothing chosen yet, or an
    /// Inworld voice chosen before the account had a BAA — is `defaultVoice`.
    public static func voice(forCloudVoice voice: String) -> String {
        isAssemblyAIVoice(voice) ? voice : defaultVoice
    }

    /// Used only when nothing of AssemblyAI's has been chosen. Cloyd, the
    /// owner's pick by ear (2026-12-09) from all 23 rendered side by side.
    public static let defaultVoice = "aai-cloyd"

    public static func isAssemblyAIVoice(_ id: String) -> Bool { id.hasPrefix("aai-") }

    /// One library voice, as Settings offers it.
    public struct Voice: Sendable, Equatable {
        public let id: String
        public let name: String
        public let male: Bool
        public let accent: String
        /// AssemblyAI's own words for it, shortened.
        public let detail: String

        /// What the picker shows: "Percival — British male, older, resonant".
        public var label: String { "\(shortLabel), \(detail)" }
        /// What the chosen voice reads as beside "Voice": "Percival — British
        /// male", the same shape as Kokoro's and Inworld's, so the row keeps
        /// room for its description.
        public var shortLabel: String { "\(name) — \(accent) \(male ? "male" : "female")" }

        /// The Kokoro voice that stands in when the cloud cannot speak: the
        /// same sex and the nearest accent Kokoro has (British or American),
        /// so a reply does not change person halfway.
        public var localTwin: String {
            let british = ["British", "Scottish"].contains(accent)
            switch (british, male) {
            case (true, true): return "bm_george"
            case (true, false): return "bf_emma"
            case (false, true): return "am_michael"
            case (false, false): return "af_heart"
            }
        }
    }

    /// Every English library voice AssemblyAI lists, in its order
    /// (assemblyai.com/docs/tts/voices, read 2026-12-09). Each was rendered
    /// through the service on 2026-12-09, so none of these is a name the
    /// server refuses. The ids are AssemblyAI's slugs; the names and
    /// descriptions are its own.
    public static let voices: [Voice] = [
        .init(id: "aai-aaliyah", name: "Aaliyah", male: false, accent: "American", detail: "young, smooth and clear"),
        .init(id: "aai-abdiel", name: "Abdiel", male: true, accent: "Scottish", detail: "older, warm and calm"),
        .init(id: "aai-annabelle", name: "Annabelle", male: false, accent: "American", detail: "young, high and soft"),
        .init(id: "aai-april", name: "April", male: false, accent: "American", detail: "young, fast-paced"),
        .init(id: "aai-audrey", name: "Audrey", male: false, accent: "American", detail: "middle-aged, warm and low-key"),
        .init(id: "aai-buford", name: "Buford", male: true, accent: "British", detail: "older, deep and resonant"),
        .init(id: "aai-carrie", name: "Carrie", male: false, accent: "British", detail: "middle-aged, crisp"),
        .init(id: "aai-cloyd", name: "Cloyd", male: true, accent: "British", detail: "older, crisp and high"),
        .init(id: "aai-dorsey", name: "Dorsey", male: true, accent: "American", detail: "older, raspy"),
        .init(id: "aai-ernest", name: "Ernest", male: true, accent: "American", detail: "middle-aged, high"),
        .init(id: "aai-ewald", name: "Ewald", male: true, accent: "American", detail: "middle-aged, even"),
        .init(id: "aai-gunnar", name: "Gunnar", male: true, accent: "American", detail: "older, calm"),
        .init(id: "aai-hailey", name: "Hailey", male: false, accent: "American", detail: "young, expressive"),
        .init(id: "aai-kyla", name: "Kyla", male: false, accent: "American", detail: "young, energetic"),
        .init(id: "aai-lilla", name: "Lilla", male: false, accent: "British", detail: "middle-aged, bright and energetic"),
        .init(id: "aai-nancy", name: "Nancy", male: false, accent: "British", detail: "middle-aged, measured"),
        .init(id: "aai-percival", name: "Percival", male: true, accent: "British", detail: "older, resonant"),
        .init(id: "aai-peter", name: "Peter", male: true, accent: "American", detail: "middle-aged, clear"),
        .init(id: "aai-sara", name: "Sara", male: false, accent: "American", detail: "young, soft-spoken"),
        .init(id: "aai-steven", name: "Steven", male: true, accent: "Australian", detail: "middle-aged, deep"),
        .init(id: "aai-titus", name: "Titus", male: true, accent: "American", detail: "young, low"),
        .init(id: "aai-troy", name: "Troy", male: true, accent: "Scottish", detail: "young, deep and slow"),
        .init(id: "aai-yasmin", name: "Yasmin", male: false, accent: "British", detail: "middle-aged, firm"),
    ]

    private static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }
}

/// The calls a cloud voice backend makes of its session, so one backend can
/// drive either vendor (`CloudTtsRouter`).
public protocol CloudTtsSession: Actor {
    func connect() async throws
    @discardableResult func prepareForTurn() async throws -> InworldRewarm
    func stream(_ text: String, voice: String) async throws -> AsyncThrowingStream<[Float], Error>
    @discardableResult func cancel() async -> Int?
    func close()
}

extension InworldSession: CloudTtsSession {}

public actor AssemblyAITtsSession: CloudTtsSession {

    /// The socket closes after `inactivity_timeout` idle seconds (120, sent by
    /// the edge). Ten seconds of margin for a server clock that counts from
    /// its own last frame.
    public static let idleLimit: TimeInterval = 110

    /// How long opening waits for `Begin`. It came in 141–327 ms on
    /// 2026-12-09; past this a local voice is the better answer.
    public static let beginTimeout: TimeInterval = 5

    /// How long one attempt may spend opening the socket, before `Begin` is
    /// even awaited. Every render waits on the one connect in flight, so a
    /// connect that never answers is not one slow sentence: it is the
    /// premium voice gone until the app quits. On 2026-12-09 exactly that
    /// happened — the opening handshake's ping was never answered (the
    /// socket's own fix is in `URLSessionInworldSocket.open`), and every
    /// sentence for twenty minutes waited 3 s on it and then fell to the
    /// local voice, which the owner heard as the voice "glitching and
    /// talking gibberish". Measured opens took 141–327 ms.
    public static let openTimeout: TimeInterval = 5

    private let credentials: InworldCredentialSource
    private let openSocket: InworldSocketFactory
    private let now: @Sendable () -> Date
    private let openLimit: TimeInterval

    private var socket: (any InworldSocket)?
    /// The voice the open socket was opened with.
    private var socketVoice: String?
    /// When the service ends the session (`Begin.expires_at`).
    private var sessionEnds: Date?
    private var socketGeneration = 0
    private var reader: Task<Void, Never>?
    private var connecting: Task<Void, Error>?
    private var lastActivity: Date?
    /// Cancels sent and not yet answered. Every frame is dropped while this
    /// is above zero: they belong to the request that was cancelled.
    private var cancelsPending = 0

    private struct Render {
        let continuation: AsyncThrowingStream<[Float], Error>.Continuation
        let began: Date
    }
    private var current: Render?

    public init(credentials: @escaping InworldCredentialSource,
                openSocket: @escaping InworldSocketFactory,
                now: @escaping @Sendable () -> Date = { Date() },
                openTimeout: TimeInterval = AssemblyAITtsSession.openTimeout) {
        self.credentials = credentials
        self.openSocket = openSocket
        self.now = now
        self.openLimit = openTimeout
    }

    public var isConnected: Bool { socket != nil }

    public func connect() async throws {
        try await ensureConnected(voice: socketVoice ?? AssemblyAITtsWire.defaultVoice)
    }

    @discardableResult
    public func prepareForTurn() async throws -> InworldRewarm {
        if current != nil { return .warm }
        let voice = socketVoice ?? AssemblyAITtsWire.defaultVoice
        if socket == nil {
            try await ensureConnected(voice: voice)
            return .opened
        }
        if isStale, let last = lastActivity {
            let idle = now().timeIntervalSince(last)
            dropSocket()
            try await ensureConnected(voice: voice)
            return .reopened(idleSeconds: Int(idle))
        }
        if let socket {
            let generation = socketGeneration
            if !(await InworldSession.answers(socket, within: InworldSession.pingTimeout)) {
                guard current == nil, generation == socketGeneration else { return .warm }
                dropSocket()
                try await ensureConnected(voice: voice)
                return .replacedDead
            }
        }
        return .warm
    }

    /// Idle past the service's timeout, or within a minute of the session's
    /// end: either way the socket is about to be closed under a render.
    private var isStale: Bool {
        let t = now()
        if let last = lastActivity, t.timeIntervalSince(last) >= Self.idleLimit { return true }
        if let ends = sessionEnds, ends.timeIntervalSince(t) < 60 { return true }
        return false
    }

    /// One passage's audio as it arrives: a `Generate` (split at the
    /// service's 2,000-character limit) and a `Flush`, finished on its
    /// `FlushDone`, early on `cancel()`, and thrown on `Error` or a lost
    /// socket.
    public func stream(_ text: String, voice cloudVoice: String) async throws -> AsyncThrowingStream<[Float], Error> {
        if current != nil {
            // A render nobody finished consuming: stop the server too, or its
            // remaining audio would be read as this one's.
            _ = await cancel()
        }
        let voice = AssemblyAITtsWire.voice(forCloudVoice: cloudVoice)
        if socket != nil, isStale || socketVoice != voice { dropSocket() }
        var attempt = 0
        while true {
            do {
                try await ensureConnected(voice: voice)
                guard let socket else { throw InworldError.unreachable("no socket after connect") }
                let (stream, continuation) = AsyncThrowingStream<[Float], Error>.makeStream()
                current = Render(continuation: continuation, began: Date())
                do {
                    for piece in Self.pieces(of: text) {
                        try await socket.send(AssemblyAITtsWire.generate(piece))
                    }
                    try await socket.send(AssemblyAITtsWire.flush)
                    lastActivity = now()
                } catch {
                    current = nil
                    throw error
                }
                continuation.onTermination = { [weak self] reason in
                    guard case .cancelled = reason else { return }
                    Task { _ = await self?.cancel() }
                }
                return stream
            } catch let error as InworldError {
                throw error
            } catch {
                if !(error is CancellationError), attempt == 0, socket != nil {
                    dropSocket()
                    attempt += 1
                    continue
                }
                throw error
            }
        }
    }

    /// Stop the passage that is rendering: `Cancel`, which stops synthesis
    /// and discards what is unspoken, and drop its frames until the service
    /// says `Cancelled`. Returns how long the render had run, nil if none was.
    @discardableResult
    public func cancel() async -> Int? {
        guard let render = current else { return nil }
        current = nil
        let ms = Int(Date().timeIntervalSince(render.began) * 1000)
        render.continuation.finish()
        if let socket {
            cancelsPending += 1
            do {
                try await socket.send(AssemblyAITtsWire.cancel)
            } catch {
                // The socket is gone; the next render opens another.
                dropSocket()
            }
        }
        return ms
    }

    public func close() {
        if let render = current {
            render.continuation.finish()
            current = nil
        }
        if let socket { Task { try? await socket.send(AssemblyAITtsWire.terminate) } }
        dropSocket()
    }

    /// Text in pieces the service accepts. Consecutive `Generate` texts are
    /// joined as sent, so a cut anywhere is heard as no cut at all; it falls
    /// at a space where there is one.
    static func pieces(of text: String) -> [String] {
        let limit = AssemblyAITtsWire.maxGenerateCharacters
        guard text.count > limit else { return [text] }
        var out: [String] = []
        var rest = Substring(text)
        while rest.count > limit {
            let window = rest.prefix(limit)
            let cut = window.lastIndex(of: " ").map { rest.index(after: $0) } ?? window.endIndex
            out.append(String(rest[rest.startIndex..<cut]))
            rest = rest[cut...]
        }
        if !rest.isEmpty { out.append(String(rest)) }
        return out
    }

    // MARK: Connection

    private func ensureConnected(voice: String) async throws {
        if socket != nil { return }
        if let inFlight = connecting {
            // Someone else's connect: share it, but if it fails, this render
            // gets one of its own rather than that one's verdict — it may
            // have been the one a stalled render walked away from.
            _ = try? await inFlight.value
            if socket != nil { return }
            if let again = connecting, again != inFlight {
                try await again.value
                if socket != nil { return }
            }
        }
        let attempt = Task { try await self.openFresh(voice: voice) }
        connecting = attempt
        defer { if connecting == attempt { connecting = nil } }
        try await attempt.value
    }

    /// Two tries, each with a fresh credential: the token is reusable for its
    /// minute, but asking again costs nothing and covers one that expired.
    private func openFresh(voice: String) async throws {
        if socket != nil { return }
        var lastError: Error?
        for _ in 0..<2 {
            let credential = try await credentials()
            let url = AssemblyAITtsWire.socketURL(credential.socketURL, voice: voice)
            do {
                let opened = try await Self.bounded(openLimit) { [openSocket] in
                    try await openSocket(InworldCredential(socketURL: url, token: credential.token))
                }
                let ends = try await Self.awaitBegin(on: opened)
                socket = opened
                socketVoice = voice
                sessionEnds = ends
                cancelsPending = 0
                lastActivity = now()
                startReader(opened)
                return
            } catch {
                lastError = error
            }
        }
        throw InworldError.unreachable(String(describing: lastError ?? InworldError.unreachable("")))
    }

    /// `open` within `seconds`, or `InworldError.unreachable`. A socket that
    /// turns up after the deadline is closed, not leaked.
    static func bounded(_ seconds: TimeInterval,
                        _ open: @escaping @Sendable () async throws -> any InworldSocket) async throws -> any InworldSocket {
        let once = OneShot()
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<any InworldSocket, Error>) in
            Task {
                do {
                    let socket = try await open()
                    if once.claim() { c.resume(returning: socket) } else { socket.close() }
                } catch {
                    if once.claim() { c.resume(throwing: error) }
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                if once.claim() {
                    c.resume(throwing: InworldError.unreachable("the socket did not open in \(String(format: "%.1f", seconds)) s"))
                }
            }
        }
    }

    /// The first frame, which must be `Begin`; anything else closes the
    /// socket and throws. Bounded, because a socket that never speaks would
    /// otherwise hold the reply's first word.
    static func awaitBegin(on socket: any InworldSocket) async throws -> Date? {
        let once = OneShot()
        do {
            return try await withCheckedThrowingContinuation { (c: CheckedContinuation<Date?, Error>) in
                Task {
                    do {
                        let event = AssemblyAITtsWire.parse(try await socket.receive())
                        guard once.claim() else { return }
                        switch event {
                        case .begin(let ends): c.resume(returning: ends)
                        case .error(let message): c.resume(throwing: InworldError.rejected(message))
                        default: c.resume(throwing: InworldError.rejected("the first frame was not Begin"))
                        }
                    } catch {
                        if once.claim() { c.resume(throwing: error) }
                    }
                }
                Task {
                    try? await Task.sleep(nanoseconds: UInt64(beginTimeout * 1_000_000_000))
                    if once.claim() { c.resume(throwing: InworldError.unreachable("no Begin in \(Int(beginTimeout)) s")) }
                }
            }
        } catch {
            socket.close()
            throw error
        }
    }

    private func startReader(_ socket: any InworldSocket) {
        reader?.cancel()
        let generation = socketGeneration
        reader = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    let text = try await socket.receive()
                    await self?.handle(AssemblyAITtsWire.parse(text))
                } catch {
                    await self?.connectionLost(error, generation: generation)
                    return
                }
            }
        }
    }

    private func dropSocket() {
        reader?.cancel()
        reader = nil
        socket?.close()
        socket = nil
        socketVoice = nil
        sessionEnds = nil
        cancelsPending = 0
        socketGeneration += 1
    }

    private func connectionLost(_ error: Error, generation: Int) {
        guard generation == socketGeneration else { return }
        if let render = current {
            render.continuation.finish(throwing: InworldError.connectionLost(String(describing: error)))
            current = nil
        }
        dropSocket()
    }

    // MARK: Events

    private func handle(_ event: AssemblyAITtsWire.Event) {
        lastActivity = now()
        switch event {
        case .cancelled:
            cancelsPending = max(0, cancelsPending - 1)
        case .audio(_, let pcm):
            guard cancelsPending == 0, let render = current else { return }
            render.continuation.yield(InworldWire.pcm16ToFloats(pcm))
        case .flushDone:
            guard cancelsPending == 0, let render = current else { return }
            render.continuation.finish()
            current = nil
        case .error(let message):
            // Always the last frame: the socket closes after it.
            if let render = current {
                render.continuation.finish(throwing: InworldError.rejected(message))
                current = nil
            }
        case .begin, .other:
            break
        }
    }
}
