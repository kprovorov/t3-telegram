import Foundation
import XCTest
import AgentsProtocol

/// A recorded WebSocket conversation, `Fixtures/<name>.json`. See `Recorder/record.mjs`.
struct Recording {
    struct Frame {
        let isFromServer: Bool
        let json: JSONValue
    }

    let frames: [Frame]

    init(_ name: String) throws {
        self.frames = try XCTUnwrap(loadFixture(name).array).map { entry in
            Frame(isFromServer: entry["from"]?.string == "server", json: try XCTUnwrap(entry["frame"]))
        }
    }

    /// Every message the server sent, decoded from the bytes of its frame.
    func serverMessages() throws -> [ServerMessage] {
        try self.frames.filter(\.isFromServer).flatMap { try ServerMessage.decode(frame: JSONEncoder().encode($0.json)) }
    }

    /// The messages the client sent with this `_tag`.
    func clientMessages(_ tag: String) -> [JSONValue] {
        self.frames.filter { !$0.isFromServer }.map(\.json).filter { $0["_tag"]?.string == tag }
    }

    /// The id and payload of the n-th request for a method.
    func request(_ method: String, _ index: Int = 0) throws -> (id: RequestId, payload: JSONValue) {
        let requests = self.clientMessages("Request").filter { $0["tag"]?.string == method }
        let request = try XCTUnwrap(requests.dropFirst(index).first, "no request \(index) for \(method)")
        return (RequestId(try XCTUnwrap(request["id"]?.string)), try XCTUnwrap(request["payload"]))
    }

    func exit(of id: RequestId) throws -> RPCExit {
        for case let .exit(requestId, exit) in try self.serverMessages() where requestId == id {
            return exit
        }
        throw MissingExit(id: id)
    }

    func response<Call: RPCCall>(to _: Call.Type, _ index: Int = 0) throws -> Call.Response {
        try Call.response(from: self.exit(of: self.request(Call.tag, index).id))
    }

    func items<Stream: RPCStream>(of _: Stream.Type, _ index: Int = 0) throws -> [Stream.Item] {
        let id = try self.request(Stream.tag, index).id
        var items: [Stream.Item] = []
        for case let .chunk(requestId, values) in try self.serverMessages() where requestId == id {
            items += try values.map(Stream.item(from:))
        }
        return items
    }
}

struct MissingExit: Error {
    let id: RequestId
}

func loadFixture(_ name: String) throws -> JSONValue {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/\(name).json")
    return try JSONValue(parsing: Data(contentsOf: url))
}

func json(_ text: String) throws -> JSONValue {
    try JSONValue(parsing: Data(text.utf8))
}

extension JSONValue {
    func changing(_ key: String, _ change: (JSONValue) throws -> JSONValue) throws -> JSONValue {
        var fields = try self.decode([String: JSONValue].self)
        fields[key] = try change(XCTUnwrap(fields[key], key))
        return .object(fields)
    }

    func appending(_ element: JSONValue, to key: String) throws -> JSONValue {
        try self.changing(key) { .array(try XCTUnwrap($0.array) + [element]) }
    }
}
