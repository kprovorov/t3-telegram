import AgentsProtocol
import Foundation

/// Names a server for good, whatever its address: its `environmentId`.
public typealias ServerId = WireId<PairedServer>

/// A server this device is paired with. Holds nothing secret; the app keeps the list of them.
public struct PairedServer: Codable, Hashable, Sendable {
    public let id: ServerId
    /// What the server calls itself.
    public var label: String
    public var address: ServerAddress

    public init(id: ServerId, label: String, address: ServerAddress) {
        self.id = id
        self.label = label
        self.address = address
    }
}

/// What lets this device into one server.
public struct ServerCredentials: Hashable, Sendable {
    public let key: ProofKey
    public let accessToken: Secret
    /// Of the token. The session itself goes on for 30 days after each renewal.
    public let expiresAt: Date

    init(key: ProofKey, token: AccessToken, now: Date) {
        self.key = key
        self.accessToken = token.accessToken
        self.expiresAt = now.addingTimeInterval(TimeInterval(token.expiresIn))
    }
}

/// Written out by hand, and not `Codable`, so that credentials are only ever encoded for a credential store.
extension ServerCredentials {
    private struct Stored: Codable {
        let key: Data
        let accessToken: String
        let expiresAt: Date
    }

    /// Reads what `dataToStore` wrote.
    public init(stored data: Data) throws {
        let stored = try JSONDecoder().decode(Stored.self, from: data)
        self.key = try ProofKey(rawRepresentation: stored.key)
        self.accessToken = Secret(stored.accessToken)
        self.expiresAt = stored.expiresAt
    }

    /// All of it, unprotected. Only for a safe place.
    public func dataToStore() throws -> Data {
        try JSONEncoder().encode(
            Stored(key: self.key.rawRepresentation, accessToken: self.accessToken.value, expiresAt: self.expiresAt)
        )
    }
}

/// Keeps the credentials of each server. Called from any thread.
public protocol CredentialStore: Sendable {
    /// Nil only if there are none, or none that can ever be read. If they cannot be read now, as in a locked Keychain,
    /// throw: nil means pairing again.
    func credentials(for server: ServerId) throws -> ServerCredentials?
    /// Nil removes them.
    func setCredentials(_ credentials: ServerCredentials?, for server: ServerId) throws
}

/// Forgets everything when it goes away. For tests and tools.
public final class InMemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [ServerId: ServerCredentials] = [:]

    public init() {}

    public func credentials(for server: ServerId) -> ServerCredentials? {
        self.lock.withLock { self.stored[server] }
    }

    public func setCredentials(_ credentials: ServerCredentials?, for server: ServerId) {
        self.lock.withLock { self.stored[server] = credentials }
    }
}
