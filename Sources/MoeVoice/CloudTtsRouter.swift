import Foundation

/// One cloud voice backend, two vendors: the session is chosen by the vendor
/// the credential names, because only the edge knows which one this account
/// may use (Inworld, or AssemblyAI under a BAA) and it says so on the grant.
///
/// The first credential is minted before any session exists, so it decides
/// which one to build, and that same credential is the one the session
/// connects with — a mint is counted and charged on the edge, so none is
/// spent finding out. If a later credential names another vendor (a BAA
/// signed while Moe is running), the session in use is closed and the other
/// built with that credential: a token is never handed to the wrong
/// vendor's protocol.
public actor CloudTtsRouter: CloudTtsSession {

    /// A credential and the vendor it is for (`"inworld"`, `"assemblyai"`).
    public struct Tagged: Sendable {
        public let vendor: String
        public let credential: InworldCredential
        public init(vendor: String, credential: InworldCredential) {
            self.vendor = vendor
            self.credential = credential
        }
    }

    public typealias Source = @Sendable () async throws -> Tagged
    /// Builds the session for a vendor, given the credential source it must
    /// use. Nil for a vendor this build does not speak.
    public typealias Factory = @Sendable (_ vendor: String, _ credentials: @escaping InworldCredentialSource) -> (any CloudTtsSession)?

    /// Thrown to a session whose next credential is for another vendor; the
    /// router catches it and switches. Never reaches a caller.
    struct VendorChanged: Error {}

    public enum RouterError: Error, Equatable {
        case unknownVendor(String)
    }

    private let mint: Source
    private let make: Factory
    private var active: (vendor: String, session: any CloudTtsSession)?
    /// Minted and not yet used: the one that chose the vendor, or one that
    /// arrived for another vendor than the session asking.
    private var parked: Tagged?

    public init(mint: @escaping Source, make: @escaping Factory) {
        self.mint = mint
        self.make = make
    }

    /// The vendor of the session in use, for the log. Nil before the first
    /// connect.
    public var vendor: String? { active?.vendor }

    public func connect() async throws {
        try await routed { try await $0.connect() }
    }

    @discardableResult
    public func prepareForTurn() async throws -> InworldRewarm {
        try await routed { try await $0.prepareForTurn() }
    }

    public func stream(_ text: String, voice: String) async throws -> AsyncThrowingStream<[Float], Error> {
        try await routed { try await $0.stream(text, voice: voice) }
    }

    @discardableResult
    public func cancel() async -> Int? {
        guard let session = active?.session else { return nil }
        return await session.cancel()
    }

    public func close() {
        if let session = active?.session { Task { await session.close() } }
    }

    // MARK: -

    private func routed<T: Sendable>(_ body: @Sendable (any CloudTtsSession) async throws -> T) async throws -> T {
        let session = try await currentSession()
        do {
            return try await body(session)
        } catch {
            guard parked != nil, parked?.vendor != active?.vendor else { throw error }
            // A credential for the other vendor arrived: switch, once.
            await session.close()
            active = nil
            return try await body(try await currentSession())
        }
    }

    private func currentSession() async throws -> any CloudTtsSession {
        if let active { return active.session }
        let first: Tagged
        if let parked { first = parked } else { first = try await mint() }
        parked = first
        let vendor = first.vendor
        guard let session = make(vendor, { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.credential(for: vendor)
        }) else {
            parked = nil
            throw RouterError.unknownVendor(vendor)
        }
        active = (vendor, session)
        return session
    }

    /// A session's credential source: the parked one if it is for this
    /// vendor, else a fresh mint — which, if it names another vendor, is
    /// parked for the switch and refused to this session.
    private func credential(for vendor: String) async throws -> InworldCredential {
        if let p = parked {
            // Already holding the other vendor's: no second mint to learn it.
            guard p.vendor == vendor else { throw VendorChanged() }
            parked = nil
            return p.credential
        }
        let fresh = try await mint()
        guard fresh.vendor == vendor else {
            parked = fresh
            throw VendorChanged()
        }
        return fresh.credential
    }
}
