import AgentsProtocol
import Foundation

/// Where a server answers: scheme, host and port, without a path.
public struct ServerAddress: Hashable, Sendable, CustomStringConvertible {
    /// Such as `http://192.168.1.20:3773`, without the port if it is the scheme's own. The server writes its address the
    /// same way and compares it with the one in a `ProofKey` proof.
    public let description: String

    /// Takes any URL on the server, also its `ws` one. Nil if it is not one of a web server.
    public init?(_ text: String) {
        guard let given = URLComponents(string: text), let host = given.host, !host.isEmpty else { return nil }
        var origin = URLComponents()
        switch given.scheme?.lowercased() {
        case "http", "ws": origin.scheme = "http"
        case "https", "wss": origin.scheme = "https"
        default: return nil
        }
        origin.host = host.lowercased()
        origin.port = given.port == (origin.scheme == "http" ? 80 : 443) ? nil : given.port
        guard let description = origin.string, URL(string: description) != nil else { return nil }
        self.description = description
    }

    /// `path` starts with a slash and needs no escaping.
    public func url(path: String, query: [URLQueryItem] = []) -> URL {
        var components = URLComponents(string: self.description)!
        components.path = path
        components.queryItems = query.isEmpty ? nil : query
        return components.url!
    }
}

extension ServerAddress: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let address = ServerAddress(try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an address of a server")
        }
        self = address
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(self.description)
    }
}

/// What `t3 pair` prints and shows as a QR code: where the server is, and a code that pairs one device with it, once.
public struct PairingLink: Hashable, Sendable {
    public let address: ServerAddress
    public let code: Secret

    public init(address: ServerAddress, code: Secret) {
        self.address = address
        self.code = code
    }

    /// Reads the three forms of T3 Code's `remote.ts`:
    /// `http://<server>/pair#token=<code>`, `t3code://pair?pairingUrl=<the first form>`, and
    /// `https://<website>/pair?host=<server>#token=<code>`.
    public init?(_ text: String) {
        guard let link = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        if let scheme = link.scheme?.lowercased(), scheme == "t3code" || scheme.hasPrefix("t3code-") {
            guard link.host == "pair", let inner = link.parameter("pairingUrl"), !inner.lowercased().hasPrefix("t3code") else { return nil }
            self.init(inner)
            return
        }

        var fragment = URLComponents()
        fragment.percentEncodedQuery = link.percentEncodedFragment
        guard let page = link.string, let pageAddress = ServerAddress(page),
              let code = fragment.parameter("token") ?? link.parameter("token") else { return nil }
        guard let host = link.parameter("host") else {
            self.init(address: pageAddress, code: Secret(code))
            return
        }
        guard let address = ServerAddress(host.contains("://") ? host : "https://\(host)") else { return nil }
        self.init(address: address, code: Secret(code))
    }
}

extension URLComponents {
    fileprivate func parameter(_ name: String) -> String? {
        let value = self.queryItems?.first { $0.name == name }?.value?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }
}
