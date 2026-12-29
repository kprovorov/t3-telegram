import Foundation

/// Reads JSON text into a `JSONValue`.
///
/// `JSONDecoder` is not used for this because it refuses a whole frame over one half of an emoji, which JavaScript leaves
/// behind when it cuts text, and because decoding a recursive type with it overflows the small stack of a background
/// thread at a nesting of about 200. For the same reason this parser keeps its own stack.
struct JSONParser {
    struct Failure: Error {
        let offset: Int
    }

    /// An array or an object that is still being read. An object has the key its next value belongs to.
    private struct Container {
        var key: String?
        var values: [JSONValue] = []
        var fields: [String: JSONValue] = [:]
    }

    private static let maximumDepth = 512

    private let bytes: UnsafeBufferPointer<UInt8>
    private var position = 0

    static func parse(_ data: Data) throws -> JSONValue {
        try ContiguousArray(data).withUnsafeBufferPointer { bytes in
            var parser = JSONParser(bytes: bytes)
            let value = try parser.value()
            parser.skipSpace()
            guard parser.position == bytes.count else { throw parser.failure }
            return value
        }
    }

    private init(bytes: UnsafeBufferPointer<UInt8>) {
        self.bytes = bytes
    }

    private var failure: Failure { Failure(offset: self.position) }

    /// The next byte, or 0 at the end, which is never valid where it is asked for.
    private var next: UInt8 {
        self.position < self.bytes.count ? self.bytes[self.position] : 0
    }

    private mutating func skipSpace() {
        while [0x20, 0x0a, 0x0d, 0x09].contains(self.next) { self.position += 1 }
    }

    private mutating func skip(_ character: Unicode.Scalar) -> Bool {
        guard self.next == UInt8(ascii: character) else { return false }
        self.position += 1
        return true
    }

    private mutating func expect(_ character: Unicode.Scalar) throws {
        guard self.skip(character) else { throw self.failure }
    }

    private mutating func value() throws -> JSONValue {
        var containers: [Container] = []
        while true {
            guard containers.count <= Self.maximumDepth else { throw self.failure }
            self.skipSpace()
            var value: JSONValue
            if self.skip("[") {
                self.skipSpace()
                guard self.skip("]") else {
                    containers.append(Container())
                    continue
                }
                value = .array([])
            } else if self.skip("{") {
                self.skipSpace()
                guard self.skip("}") else {
                    containers.append(Container(key: try self.key()))
                    continue
                }
                value = .object([:])
            } else {
                value = try self.scalar()
            }

            // The value may be the last one of its container, and that the last one of the next, and so on.
            while true {
                guard let last = containers.indices.last else { return value }
                self.skipSpace()
                if let key = containers[last].key {
                    containers[last].fields[key] = value
                    if self.skip(",") {
                        self.skipSpace()
                        containers[last].key = try self.key()
                        break
                    }
                    try self.expect("}")
                    value = .object(containers.removeLast().fields)
                } else {
                    containers[last].values.append(value)
                    if self.skip(",") { break }
                    try self.expect("]")
                    value = .array(containers.removeLast().values)
                }
            }
        }
    }

    private mutating func key() throws -> String {
        let key = try self.string()
        self.skipSpace()
        try self.expect(":")
        return key
    }

    private mutating func scalar() throws -> JSONValue {
        switch self.next {
        case UInt8(ascii: "\""): return .string(try self.string())
        case UInt8(ascii: "t"): return try self.word("true", .bool(true))
        case UInt8(ascii: "f"): return try self.word("false", .bool(false))
        case UInt8(ascii: "n"): return try self.word("null", .null)
        default: return try self.number()
        }
    }

    private mutating func word(_ word: StaticString, _ value: JSONValue) throws -> JSONValue {
        for index in 0 ..< word.utf8CodeUnitCount {
            guard self.next == word.utf8Start[index] else { throw self.failure }
            self.position += 1
        }
        return value
    }

    private mutating func number() throws -> JSONValue {
        let start = self.position
        _ = self.skip("-")
        if !self.skip("0") { try self.digits() }
        var isInteger = true
        if self.skip(".") {
            isInteger = false
            try self.digits()
        }
        if self.skip("e") || self.skip("E") {
            isInteger = false
            if !self.skip("+") { _ = self.skip("-") }
            try self.digits()
        }
        let text = String(decoding: self.bytes[start ..< self.position], as: UTF8.self)
        if isInteger, let value = Int64(text) { return .integer(value) }
        guard let value = Double(text), value.isFinite else { throw self.failure }
        return .number(value)
    }

    private mutating func digits() throws {
        let start = self.position
        while (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(self.next) { self.position += 1 }
        guard self.position > start else { throw self.failure }
    }

    private mutating func string() throws -> String {
        try self.expect("\"")
        var start = self.position
        var text = ""
        while true {
            switch self.next {
            case UInt8(ascii: "\""):
                text += String(decoding: self.bytes[start ..< self.position], as: UTF8.self)
                self.position += 1
                return text
            case UInt8(ascii: "\\"):
                text += String(decoding: self.bytes[start ..< self.position], as: UTF8.self)
                self.position += 1
                text.unicodeScalars.append(try self.escaped())
                start = self.position
            case 0 ..< 0x20:
                throw self.failure
            default:
                self.position += 1
            }
        }
    }

    /// What follows a backslash.
    private mutating func escaped() throws -> Unicode.Scalar {
        let character = self.next
        self.position += 1
        switch character {
        case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): return Unicode.Scalar(character)
        case UInt8(ascii: "b"): return "\u{8}"
        case UInt8(ascii: "f"): return "\u{c}"
        case UInt8(ascii: "n"): return "\n"
        case UInt8(ascii: "r"): return "\r"
        case UInt8(ascii: "t"): return "\t"
        case UInt8(ascii: "u"): break
        default: throw self.failure
        }
        let unit = try self.codeUnit()
        // An emoji is two units. The half of one becomes U+FFFD, which is one unit long too, so that offsets still fit.
        guard UTF16.isLeadSurrogate(unit) else { return Unicode.Scalar(unit) ?? "\u{fffd}" }
        let afterLead = self.position
        if self.skip("\\"), self.skip("u") {
            let trail = try self.codeUnit()
            if UTF16.isTrailSurrogate(trail) { return UTF16.decode(UTF16.EncodedScalar([unit, trail])) }
        }
        self.position = afterLead
        return "\u{fffd}"
    }

    private mutating func codeUnit() throws -> UInt16 {
        var unit: UInt16 = 0
        for _ in 0 ..< 4 {
            guard let digit = Character(Unicode.Scalar(self.next)).hexDigitValue else { throw self.failure }
            unit = unit << 4 | UInt16(digit)
            self.position += 1
        }
        return unit
    }
}
