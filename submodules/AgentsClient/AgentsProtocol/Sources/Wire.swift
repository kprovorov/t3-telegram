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

/// A list whose unreadable elements are left out, so that one odd row cannot cost the user the whole list.
@propertyWrapper
public struct Readable<Element: Decodable>: Decodable {
    public let wrappedValue: [Element]

    public init(from decoder: Decoder) throws {
        let values = try decoder.singleValueContainer().decode([JSONValue].self)
        self.wrappedValue = values.compactMap { try? $0.decode(Element.self) }
    }
}

extension Readable: Encodable where Element: Encodable {
    public func encode(to encoder: Encoder) throws {
        try self.wrappedValue.encode(to: encoder)
    }
}

extension Readable: Equatable where Element: Equatable {}
extension Readable: Hashable where Element: Hashable {}
extension Readable: Sendable where Element: Sendable {}

/// How the items of the session list and of a session are read alike.
enum StreamItem {
    /// An item that is new or cannot be read becomes `unknown` with its sequence, so that a client can still resume after
    /// it. Only a snapshot throws: without one there is nothing to show.
    static func decode<Item>(
        from decoder: Decoder,
        known: (_ kind: String, Decoder) throws -> Item?,
        unknown: (_ kind: String, _ sequence: Int?) -> Item
    ) throws -> Item {
        let value = try JSONValue(from: decoder)
        let kind = value["kind"]?.string ?? ""
        do {
            if let item = try known(kind, decoder) { return item }
        } catch where kind != "snapshot" {}
        return unknown(kind, try? value["sequence"]?.decode(Int.self))
    }
}

/// A token or code, kept out of anything that is printed or logged.
public struct Secret: Hashable, Decodable, Sendable, ExpressibleByStringLiteral {
    public let value: String

    public init(_ value: String) {
        self.value = value
    }

    public init(stringLiteral value: String) {
        self.init(value)
    }

    public init(from decoder: Decoder) throws {
        self.init(try decoder.singleValueContainer().decode(String.self))
    }
}

extension Secret: CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    public var description: String { "<secret>" }
    public var debugDescription: String { self.description }
    public var customMirror: Mirror { Mirror(self, children: []) }
}
