import AgentsProtocol
import Foundation

/// How the server lists this device under its paired clients. A label given to `t3 pair` wins over ours.
public struct DeviceDescription: Hashable, Sendable {
    public enum Kind: String, Sendable {
        case mobile
        case tablet
        case desktop
        case bot
        case unknown
    }

    public var label: String?
    public var type: Kind
    public var os: String?

    public init(label: String? = nil, type: Kind, os: String? = nil) {
        self.label = label
        self.type = type
        self.os = os
    }
}

extension PairingLink {
    /// All that v1 does: follow and read sessions, send and answer, and preview the changes in a folder.
    static let scopes = ["orchestration:read", "orchestration:operate", "filesystem:read"]

    /// Spends the code for a session of this device, bound to a new key, and saves its credentials. Pairing with a server
    /// again replaces them; call `resume()` on its `ServerConnection` then. Throws `ServerError` and
    /// `CancellationError`.
    ///
    /// Sends nothing to an address that `isExposedToNetwork`, and throws `unencryptedConnection`, unless
    /// `allowingUnencryptedConnection`. Set that only after the user was warned and agreed: anybody on the network could
    /// take the code and pair a device of their own with it.
    public func pair(
        as device: DeviceDescription,
        credentials: CredentialStore,
        allowingUnencryptedConnection: Bool = false,
        transport: Transport = URLSessionTransport()
    ) async throws -> PairedServer {
        try await self.pair(
            as: device,
            credentials: credentials,
            allowingUnencryptedConnection: allowingUnencryptedConnection,
            transport: transport,
            time: TimeSource()
        )
    }

    func pair(
        as device: DeviceDescription,
        credentials store: CredentialStore,
        allowingUnencryptedConnection: Bool = false,
        transport: Transport,
        time: TimeSource
    ) async throws -> PairedServer {
        guard allowingUnencryptedConnection || !self.address.isExposedToNetwork else { throw ServerError.unencryptedConnection }
        let api = ServerAPI(address: self.address, transport: transport, time: time)
        let environment = try await api.environment()
        let server = PairedServer(id: ServerId(environment.environmentId), label: environment.label, address: self.address)

        // The code works once, so do not spend it while the store is locked.
        do {
            _ = try store.credentials(for: server.id)
        } catch {
            throw ServerError.credentialsUnavailable
        }
        let key = ProofKey()
        let token = try await api.accessToken(
            AccessTokenRequest(
                .pairingCode(self.code),
                scopes: Self.scopes,
                clientLabel: device.label,
                clientDeviceType: device.type.rawValue,
                clientOS: device.os
            ),
            key: key
        )
        // A code for less than we asked for still pairs, with less.
        guard token.scopes.contains("orchestration:read") else { throw ServerError.accessNotGranted }
        do {
            try store.setCredentials(ServerCredentials(key: key, token: token, now: time.now()), for: server.id)
        } catch {
            throw ServerError.credentialsUnavailable
        }
        return server
    }
}
