import Foundation

/// Decodes `Decodable` types from a `JSONValue`, so that a frame needs parsing only once although the type of its
/// contents depends on which request it answers.
struct JSONValueDecoder: Decoder {
    let value: JSONValue
    let codingPath: [CodingKey]
    var userInfo: [CodingUserInfoKey: Any] { [:] }

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        guard case let .object(fields) = self.value else { throw self.mismatch([String: JSONValue].self) }
        return KeyedDecodingContainer(KeyedContainer(fields: fields, codingPath: self.codingPath))
    }

    func unkeyedContainer() throws -> UnkeyedDecodingContainer {
        guard case let .array(values) = self.value else { throw self.mismatch([JSONValue].self) }
        return UnkeyedContainer(values: values, codingPath: self.codingPath)
    }

    func singleValueContainer() throws -> SingleValueDecodingContainer {
        SingleValueContainer(decoder: self)
    }

    func unbox<T: Decodable>(_ type: T.Type) throws -> T {
        if type == JSONValue.self {
            return self.value as! T
        }
        if type == Date.self {
            guard let date = self.value.string.flatMap(WireDate.parse) else { throw self.mismatch(type) }
            return date as! T
        }
        // As `JSONEncoder` writes it. The type's own decoding expects an object.
        if type == URL.self {
            guard let url = self.value.string.flatMap(URL.init(string:)) else { throw self.mismatch(type) }
            return url as! T
        }
        return try T(from: self)
    }

    fileprivate func primitive<T: Decodable>(_ type: T.Type) throws -> T {
        let result: Any?
        switch self.value {
        case let .bool(value) where type == Bool.self: result = value
        case let .string(value) where type == String.self: result = value
        case let .integer(value) where type == Double.self: result = Double(value)
        case let .number(value) where type == Double.self: result = value
        case let .integer(value): result = (type as? any FixedWidthInteger.Type).flatMap { exactly($0, value) }
        default: result = nil
        }
        guard let result = result as? T else { throw self.mismatch(type) }
        return result
    }

    private func mismatch(_ type: Any.Type) -> DecodingError {
        let context = DecodingError.Context(codingPath: self.codingPath, debugDescription: "Expected \(type)")
        return self.value == .null ? .valueNotFound(type, context) : .typeMismatch(type, context)
    }
}

private func exactly<T: FixedWidthInteger>(_: T.Type, _ value: Int64) -> Any? {
    T(exactly: value)
}

private struct IndexKey: CodingKey {
    let intValue: Int?
    var stringValue: String { "\(self.intValue ?? 0)" }

    init(intValue: Int) {
        self.intValue = intValue
    }

    init?(stringValue: String) {
        return nil
    }
}

private struct KeyedContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let fields: [String: JSONValue]
    let codingPath: [CodingKey]

    var allKeys: [Key] { self.fields.keys.compactMap(Key.init(stringValue:)) }

    func contains(_ key: Key) -> Bool {
        self.fields[key.stringValue] != nil
    }

    func decodeNil(forKey key: Key) throws -> Bool {
        try self.decoder(key).value == .null
    }

    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
        try self.decoder(key).unbox(type)
    }

    func nestedContainer<Nested: CodingKey>(keyedBy type: Nested.Type, forKey key: Key) throws -> KeyedDecodingContainer<Nested> {
        try self.decoder(key).container(keyedBy: type)
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> UnkeyedDecodingContainer {
        try self.decoder(key).unkeyedContainer()
    }

    func superDecoder() throws -> Decoder {
        JSONValueDecoder(value: .object(self.fields), codingPath: self.codingPath)
    }

    func superDecoder(forKey key: Key) throws -> Decoder {
        try self.decoder(key)
    }

    private func decoder(_ key: Key) throws -> JSONValueDecoder {
        guard let value = self.fields[key.stringValue] else {
            throw DecodingError.keyNotFound(key, .init(codingPath: self.codingPath, debugDescription: "Missing \(key.stringValue)"))
        }
        return JSONValueDecoder(value: value, codingPath: self.codingPath + [key])
    }
}

private struct UnkeyedContainer: UnkeyedDecodingContainer {
    let values: [JSONValue]
    let codingPath: [CodingKey]
    var currentIndex = 0

    var count: Int? { self.values.count }
    var isAtEnd: Bool { self.currentIndex >= self.values.count }

    mutating func decodeNil() throws -> Bool {
        guard try self.current().value == .null else { return false }
        self.currentIndex += 1
        return true
    }

    mutating func decode<T: Decodable>(_ type: T.Type) throws -> T {
        try self.advancing { try $0.unbox(type) }
    }

    mutating func nestedContainer<Nested: CodingKey>(keyedBy type: Nested.Type) throws -> KeyedDecodingContainer<Nested> {
        try self.advancing { try $0.container(keyedBy: type) }
    }

    mutating func nestedUnkeyedContainer() throws -> UnkeyedDecodingContainer {
        try self.advancing { try $0.unkeyedContainer() }
    }

    mutating func superDecoder() throws -> Decoder {
        try self.advancing { $0 }
    }

    private func current() throws -> JSONValueDecoder {
        let path = self.codingPath + [IndexKey(intValue: self.currentIndex)]
        guard !self.isAtEnd else {
            throw DecodingError.valueNotFound(JSONValue.self, .init(codingPath: path, debugDescription: "The array has ended"))
        }
        return JSONValueDecoder(value: self.values[self.currentIndex], codingPath: path)
    }

    private mutating func advancing<T>(_ body: (JSONValueDecoder) throws -> T) throws -> T {
        let result = try body(self.current())
        self.currentIndex += 1
        return result
    }
}

private struct SingleValueContainer: SingleValueDecodingContainer {
    let decoder: JSONValueDecoder

    var codingPath: [CodingKey] { self.decoder.codingPath }

    func decodeNil() -> Bool {
        self.decoder.value == .null
    }

    // The standard library's own types ask for themselves here, so these must not go through `unbox`.
    func decode(_ type: Bool.Type) throws -> Bool { try self.decoder.primitive(type) }
    func decode(_ type: String.Type) throws -> String { try self.decoder.primitive(type) }
    func decode(_ type: Double.Type) throws -> Double { try self.decoder.primitive(type) }
    func decode(_ type: Float.Type) throws -> Float { Float(try self.decoder.primitive(Double.self)) }
    func decode(_ type: Int.Type) throws -> Int { try self.decoder.primitive(type) }
    func decode(_ type: Int8.Type) throws -> Int8 { try self.decoder.primitive(type) }
    func decode(_ type: Int16.Type) throws -> Int16 { try self.decoder.primitive(type) }
    func decode(_ type: Int32.Type) throws -> Int32 { try self.decoder.primitive(type) }
    func decode(_ type: Int64.Type) throws -> Int64 { try self.decoder.primitive(type) }
    func decode(_ type: UInt.Type) throws -> UInt { try self.decoder.primitive(type) }
    func decode(_ type: UInt8.Type) throws -> UInt8 { try self.decoder.primitive(type) }
    func decode(_ type: UInt16.Type) throws -> UInt16 { try self.decoder.primitive(type) }
    func decode(_ type: UInt32.Type) throws -> UInt32 { try self.decoder.primitive(type) }
    func decode(_ type: UInt64.Type) throws -> UInt64 { try self.decoder.primitive(type) }
    func decode<T: Decodable>(_ type: T.Type) throws -> T { try self.decoder.unbox(type) }
}
