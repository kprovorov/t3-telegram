import Foundation

// The HTTP bodies of pairing and sign-in: `auth.ts`, `environment.ts` and `environmentHttp.ts` in T3 Code's contracts.

/// Trades a pairing code, or the token of a session about to end, for an access token. Sent as a form, not as JSON.
public struct AccessTokenRequest: Hashable, Sendable {
    public enum Subject: Hashable, Sendable {
        case pairingCode(Secret)
        /// Renews a session. The server allows it only for tokens bound to a key (DPoP).
        case accessToken(Secret)
    }

    public static let path = "/oauth/token"

    public var subject: Subject
    /// Narrows what the pairing code grants. `nil` takes all of it.
    public var scopes: [String]?
    public var clientLabel: String?
    /// `desktop`, `mobile`, `tablet`, `bot` or `unknown`.
    public var clientDeviceType: String?
    public var clientOS: String?

    public init(_ subject: Subject, scopes: [String]? = nil, clientLabel: String? = nil, clientDeviceType: String? = nil, clientOS: String? = nil) {
        self.subject = subject
        self.scopes = scopes
        self.clientLabel = clientLabel
        self.clientDeviceType = clientDeviceType
        self.clientOS = clientOS
    }

    /// The body, for `Content-Type: application/x-www-form-urlencoded`.
    public var formEncoded: String {
        let accessTokenType = "urn:ietf:params:oauth:token-type:access_token"
        let (token, tokenType): (String, String)
        switch self.subject {
        case let .pairingCode(code): (token, tokenType) = (code.value, "urn:t3:params:oauth:token-type:environment-bootstrap")
        case let .accessToken(value): (token, tokenType) = (value.value, accessTokenType)
        }
        let fields: [(String, String?)] = [
            ("grant_type", "urn:ietf:params:oauth:grant-type:token-exchange"),
            ("subject_token", token),
            ("subject_token_type", tokenType),
            ("requested_token_type", accessTokenType),
            ("scope", self.scopes?.joined(separator: " ")),
            ("client_label", self.clientLabel),
            ("client_device_type", self.clientDeviceType),
            ("client_os", self.clientOS),
        ]
        return fields.compactMap { name, value in value.map { "\(name)=\(formEscaped($0))" } }.joined(separator: "&")
    }
}

private func formEscaped(_ text: String) -> String {
    var unescaped = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._*")
    unescaped.insert(" ")
    return text.addingPercentEncoding(withAllowedCharacters: unescaped)!.replacingOccurrences(of: " ", with: "+")
}

/// The session of this device on a server.
public struct AccessToken: Decodable, Hashable, Sendable {
    public enum TokenType: String, Sendable {
        case bearer = "Bearer"
        case dpop = "DPoP"
    }

    public let accessToken: Secret
    public let tokenType: Open<TokenType>
    /// In seconds.
    public let expiresIn: Int
    public let scope: String

    public var scopes: [String] { self.scope.split(separator: " ").map(String.init) }

    private enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
        case scope
    }
}

/// Opens one WebSocket, as `/ws?wsTicket=…`, so that the token never appears in a URL. The request has no body.
public struct WebSocketTicket: Decodable, Hashable, Sendable {
    public static let path = "/api/auth/websocket-ticket"

    public let ticket: Secret
    public let expiresAt: Date
}

/// Asks for a pairing code for another device.
public struct PairingCodeRequest: Encodable, Hashable, Sendable {
    public static let path = "/api/auth/pairing-token"

    public var label: String?
    /// `nil` grants the server's default set.
    public var scopes: [String]?

    public init(label: String? = nil, scopes: [String]? = nil) {
        self.label = label
        self.scopes = scopes
    }
}

/// A code that another device can trade for an access token, once.
public struct PairingCode: Decodable, Hashable, Sendable {
    public let id: String
    public let credential: Secret
    public let label: String?
    public let expiresAt: Date
}

/// What a server tells anybody about itself, before pairing.
public struct EnvironmentDescriptor: Decodable, Hashable, Sendable {
    public static let path = "/.well-known/t3/environment"

    public let environmentId: String
    public let label: String
    public let serverVersion: String
    /// Compare with `OrchestrationProtocol.version`. Servers that predate it omit it.
    public let orchestrationProtocolVersion: Int?
    public let capabilities: JSONValue
}

/// The body of an HTTP response that is not a success.
public struct HTTPFailure: Error, Decodable, Hashable, Sendable {
    /// Such as `auth_invalid`, `connect_approval_pending` or `orchestration_protocol_incompatible`.
    public let code: String
    public let reason: String?
    /// With the reason `invalid_credential`: `session_expired` or `session_revoked`.
    public let credentialFailureReason: String?
    public let dpopFailureReason: String?
    public let requiredScope: String?
    public let message: String?
    public let traceId: String?
    /// The version the server speaks, when it refused ours.
    public let orchestrationProtocolVersion: Int?
}
