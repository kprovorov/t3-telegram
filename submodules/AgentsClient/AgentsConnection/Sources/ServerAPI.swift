import AgentsProtocol
import Foundation

/// The HTTP requests of pairing and sign-in. Throws `ServerError`, `SessionExpired` and `CancellationError`.
struct ServerAPI: Sendable {
    /// The access token is too old. Its key can still renew it.
    struct SessionExpired: Error {}

    let address: ServerAddress
    let transport: Transport
    let time: TimeSource

    /// Asked first, before anything secret is sent: an address can belong to another machine on another network. Makes sure
    /// that it is the `expected` server, if there is one, and speaks our version.
    func environment(expected: ServerId? = nil) async throws -> EnvironmentDescriptor {
        let environment = try await self.send(
            HTTPRequest(method: "GET", url: self.address.url(path: EnvironmentDescriptor.path)),
            as: EnvironmentDescriptor.self
        )
        if let expected, environment.environmentId != expected.description { throw ServerError.anotherServer }
        guard environment.orchestrationProtocolVersion == OrchestrationProtocol.version else {
            throw ServerError.unsupportedVersion(environment.orchestrationProtocolVersion)
        }
        return environment
    }

    /// Pairs, or renews the session of an access token, even of an expired one.
    func accessToken(_ request: AccessTokenRequest, key: ProofKey) async throws -> AccessToken {
        let url = self.address.url(path: AccessTokenRequest.path)
        return try await self.send(
            HTTPRequest(
                method: "POST",
                url: url,
                headers: [
                    "Content-Type": "application/x-www-form-urlencoded",
                    "DPoP": try key.proof(method: "POST", url: url, date: self.time.now()),
                ],
                body: Data(request.formEncoded.utf8)
            ),
            as: AccessToken.self
        )
    }

    func webSocketRequest(_ credentials: ServerCredentials) async throws -> HTTPRequest {
        // `/rpc` asks for a ticket that is bound to the key too, and good for this one use.
        let ticketURL = self.address.url(path: "\(WebSocketTicket.path)/rpc")
        let ticket = try await self.send(
            HTTPRequest(method: "POST", url: ticketURL, headers: [
                "Authorization": "DPoP \(credentials.accessToken.value)",
                "DPoP": try credentials.key.proof(method: "POST", url: ticketURL, token: credentials.accessToken, date: self.time.now()),
            ]),
            as: WebSocketTicket.self
        ).ticket
        let url = self.address.url(path: "/ws", query: [
            URLQueryItem(name: "orchestrationProtocol", value: String(OrchestrationProtocol.version)),
            URLQueryItem(name: "wsTicket", value: ticket.value),
            // Large frames in parts of 48 KB. See `RPCSession`.
            URLQueryItem(name: "frameParts", value: "1"),
        ])
        return HTTPRequest(method: "GET", url: url, headers: [
            "DPoP": try credentials.key.proof(method: "GET", url: url, token: ticket, date: self.time.now()),
        ])
    }

    private func send<Response: Decodable>(_ request: HTTPRequest, as _: Response.Type) async throws -> Response {
        let response: HTTPResponse
        do {
            response = try await self.time.withTimeout(15) { try await self.transport.send(request) }
        } catch {
            try Task.checkCancellation()
            throw ServerError.unreachable
        }
        let json = try? JSONValue(parsing: response.body)
        guard response.status == 200 else {
            throw self.error(status: response.status, failure: try? json?.decode(HTTPFailure.self))
        }
        guard let value = try? json?.decode(Response.self) else { throw ServerError.unreachable }
        return value
    }

    private func error(status: Int, failure: HTTPFailure?) -> Error {
        switch (status, failure?.code) {
        case (401, "auth_invalid"):
            if failure?.credentialFailureReason == "session_expired" { return SessionExpired() }
            switch failure?.dpopFailureReason {
            case nil, "key_mismatch": return ServerError.credentialRejected
            case "time_window": return ServerError.wrongClock
            case let reason: return ServerError.refused(status: status, reason: reason)
            }
        case (426, _):
            return ServerError.unsupportedVersion(failure?.orchestrationProtocolVersion)
        default:
            if failure?.reason == "scope_not_granted" { return ServerError.accessNotGranted }
            return ServerError.refused(status: status, reason: failure?.reason ?? failure?.code)
        }
    }
}
