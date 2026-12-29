import AgentsProtocol
import Foundation

/// How the server lists this device under its paired clients. A label given to `t3 pair` wins over ours.
public struct DeviceDescription: Hashable, Sendable {
    public var label: String?
    /// `mobile`, `tablet`, `desktop`, `bot` or `unknown`.
    public var type: String
    public var os: String?

    public init(label: String? = nil, type: String, os: String? = nil) {
        self.label = label
        self.type = type
        self.os = os
    }
}

extension PairingLink {
    /// All that v1 does: follow and read sessions, send and answer, and preview the changes in a folder.
    static let scopes = ["orchestration:read", "orchestration:operate", "filesystem:read"]

    /// Spends the code for a session of this device, bound to a new key, and saves its credentials. Pairing with a server
    /// again replaces them; call `resume()` on its `ServerConnection` then. Throws `ServerError`.
    public func pair(
        as device: DeviceDescription,
        credentials: CredentialStore,
        transport: Transport = URLSessionTransport()
    ) async throws -> PairedServer {
        try await self.pair(as: device, credentials: credentials, transport: transport, time: TimeSource())
    }

    func pair(as device: DeviceDescription, credentials store: CredentialStore, transport: Transport, time: TimeSource) async throws -> PairedServer {
        let api = ServerAPI(address: self.address, transport: transport, time: time)
        let environment = try await api.environment()
        let server = PairedServer(id: ServerId(environment.environmentId), label: environment.label, address: self.address)

        // The code works once, so find out first whether the store does.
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
                clientDeviceType: device.type,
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
