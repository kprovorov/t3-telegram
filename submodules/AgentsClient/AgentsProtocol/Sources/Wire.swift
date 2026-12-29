import Foundation

public enum OrchestrationProtocol {
    /// Sent as `/ws?orchestrationProtocol=2`. The server refuses any other version with HTTP 426 and an `HTTPFailure`.
    public static let version = 2
}

/// One of a fixed set of names that a newer server may add to.
public enum Open<Known: RawRepresentable & Hashable & Sendable>: Hashable, Sendable where Known.RawValue == String {
    case known(Known)
    case unknown(String)

    public var known: Known? {
        if case let .known(value) = self { return value }
        return nil
    }
}

extension Open: Codable {
    public init(from decoder: Decoder) throws {
        let name = try decoder.singleValueContainer().decode(String.self)
        self = Known(rawValue: name).map(Open.known) ?? .unknown(name)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .known(value): try container.encode(value.rawValue)
        case let .unknown(name): try container.encode(name)
        }
    }
}

/// An opaque id. `Entity` only keeps ids of different things apart.
public struct WireId<Entity>: Hashable, Codable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let description: String

    public init(_ text: String) {
        self.description = text
    }

    public init(stringLiteral value: String) {
        self.init(value)
    }

    public init(from decoder: Decoder) throws {
        self.init(try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(self.description)
    }
}

extension WireId: Sendable {}
