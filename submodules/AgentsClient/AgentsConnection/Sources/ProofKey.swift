import AgentsProtocol
import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// The P-256 key a session is bound to (DPoP, RFC 9449). The server takes the session's token only together with a proof
/// signed by this key, so a token that leaks is worth nothing on its own.
public struct ProofKey: Hashable, Sendable {
    /// The private key. It goes into the credential store and nowhere else.
    let rawRepresentation: Data

    init() {
        self.rawRepresentation = P256.Signing.PrivateKey().rawRepresentation
    }

    init(rawRepresentation: Data) throws {
        self.rawRepresentation = try P256.Signing.PrivateKey(rawRepresentation: rawRepresentation).rawRepresentation
    }

    /// Proves one request, once: the server refuses a proof it has seen, one for another method or address, and one whose
    /// `date` is more than 5 minutes off. `token` is the access token or ticket sent along.
    func proof(method: String, url: URL, token: Secret? = nil, date: Date) throws -> String {
        let key = try P256.Signing.PrivateKey(rawRepresentation: self.rawRepresentation)
        // X and Y, 32 bytes each.
        let point = key.publicKey.rawRepresentation
        let header = Header(jwk: Header.Key(x: base64URL(point.prefix(32)), y: base64URL(point.suffix(32))))
        var target = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        target.query = nil
        let payload = Payload(
            htm: method,
            htu: target.string!,
            jti: UUID().uuidString,
            iat: Int(date.timeIntervalSince1970),
            ath: token.map { base64URL(Data(SHA256.hash(data: Data($0.value.utf8)))) }
        )
        let encoder = JSONEncoder()
        let signed = "\(base64URL(try encoder.encode(header))).\(base64URL(try encoder.encode(payload)))"
        return "\(signed).\(base64URL(try key.signature(for: Data(signed.utf8)).rawRepresentation))"
    }

    private struct Header: Encodable {
        struct Key: Encodable {
            let kty = "EC"
            let crv = "P-256"
            let x: String
            let y: String
        }

        let typ = "dpop+jwt"
        let alg = "ES256"
        let jwk: Key
    }

    private struct Payload: Encodable {
        let htm: String
        let htu: String
        let jti: String
        let iat: Int
        let ath: String?
    }
}

extension ProofKey: CustomStringConvertible, CustomReflectable {
    public var description: String { "<key>" }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

private func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}
