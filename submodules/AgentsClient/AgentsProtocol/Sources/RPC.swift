import Foundation

// Effect RPC over JSON, as `effect` 4.2.2 frames it (`RpcMessage.ts`, `RpcSerialization.layerJson`), which is what T3
// Code 0.1.18 speaks on its WebSocket. One text frame holds one message or an array of them.

/// Names one request of a connection. The client picks it; the server repeats it in every answer.
public struct RequestId: Hashable, Sendable, Codable, ExpressibleByStringLiteral, CustomStringConvertible {
    public let description: String

    public init(_ text: String) {
        self.description = text
    }

    public init(stringLiteral value: String) {
        self.init(value)
    }

    /// The protocol also allows numbers; `12` and `"12"` name the same request.
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self.init(try (try? container.decode(String.self)) ?? String(container.decode(Int64.self)))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(self.description)
    }
}

/// A method of the server, as the payload its request carries.
public protocol RPCRequest: Encodable, Sendable {
    static var tag: String { get }
}

/// A method that answers once.
public protocol RPCCall: RPCRequest {
    associatedtype Response: Decodable
}

/// A method that keeps sending items until it is interrupted. The server holds back the next chunk until the last one is
/// acknowledged with `ClientMessage.ack`.
public protocol RPCStream: RPCRequest {
    associatedtype Item: Decodable
}

extension RPCCall {
    public static func response(from exit: RPCExit) throws -> Response {
        try exit.value().decode(Response.self)
    }
}

extension RPCStream {
    public static func item(from value: JSONValue) throws -> Item {
        try value.decode(Item.self)
    }
}

/// The text frames a client sends.
public enum ClientMessage {
    public static func request<Request: RPCRequest>(id: RequestId, _ request: Request) throws -> String {
        try self.frame(RequestEnvelope(id: id, payload: request))
    }

    /// Asks for the next chunk of a stream.
    public static func ack(_ id: RequestId) throws -> String {
        try self.frame(["_tag": "Ack", "requestId": id.description])
    }

    /// Stops a request. The server still ends it with an exit, a failure whose `isInterruption` is true.
    public static func interrupt(_ id: RequestId) throws -> String {
        try self.frame(["_tag": "Interrupt", "requestId": id.description])
    }

    /// Answered with `ServerMessage.pong`.
    public static func ping() throws -> String {
        try self.frame(["_tag": "Ping"])
    }

    private static func frame<Message: Encodable>(_ message: Message) throws -> String {
        String(decoding: try JSONEncoder.wire().encode(message), as: UTF8.self)
    }
}

private struct RequestEnvelope<Payload: RPCRequest>: Encodable {
    let _tag = "Request"
    let id: RequestId
    let tag = Payload.tag
    let payload: Payload
    let headers: [[String]] = []
}

/// A message from the server.
public enum ServerMessage: Equatable, Sendable {
    /// The next items of a stream. Answer it with `ClientMessage.ack`.
    case chunk(RequestId, [JSONValue])
    /// The end of a request.
    case exit(RequestId, RPCExit)
    /// The connection itself failed, and with it every request on it.
    case defect(JSONValue)
    case pong
    /// A message of a newer server, or one that could not be read.
    case unknown(JSONValue)

    /// Throws only if the frame is not JSON.
    public static func decode(frame: Data) throws -> [ServerMessage] {
        let value = try JSONValue(parsing: frame)
        return (value.array ?? [value]).map(ServerMessage.init)
    }

    private init(_ value: JSONValue) {
        switch value["_tag"]?.string {
        case "Chunk":
            self = (try? value.decode(Chunk.self)).map { .chunk($0.requestId, $0.values) } ?? .unknown(value)
        case "Exit":
            self = (try? value.decode(Exit.self)).map { .exit($0.requestId, $0.exit) } ?? .unknown(value)
        case "Defect":
            self = .defect(value["defect"] ?? .null)
        case "Pong":
            self = .pong
        default:
            self = .unknown(value)
        }
    }

    private struct Chunk: Decodable {
        let requestId: RequestId
        let values: [JSONValue]
    }

    private struct Exit: Decodable {
        let requestId: RequestId
        let exit: RPCExit
    }
}

/// How a request ended.
public enum RPCExit: Equatable, Sendable, Decodable {
    /// `null` for a method that returns nothing, and for a stream that ended by itself.
    case success(JSONValue)
    case failure(RPCFailure)

    public init(from decoder: Decoder) throws {
        let value = try JSONValue(from: decoder)
        switch value["_tag"]?.string {
        case "Success":
            self = .success(value["value"] ?? .null)
        case "Failure":
            self = .failure(RPCFailure(causes: (value["cause"]?.array ?? []).map(RPCFailure.Cause.init)))
        default:
            self = .failure(RPCFailure(causes: [.unknown(value)]))
        }
    }

    public func value() throws -> JSONValue {
        switch self {
        case let .success(value): return value
        case let .failure(failure): throw failure
        }
    }
}

public struct RPCFailure: Error, Equatable, Sendable {
    public enum Cause: Equatable, Sendable {
        /// An error the method declares, such as `OrchestrationV2DispatchCommandError`.
        case fail(RemoteError)
        /// A bug or an unexpected condition on the server, or a request it could not read.
        case die(JSONValue)
        /// Somebody stopped the request, usually this client.
        case interrupt
        case unknown(JSONValue)

        init(_ value: JSONValue) {
            switch value["_tag"]?.string {
            case "Fail": self = .fail(RemoteError(value: value["error"] ?? .null))
            case "Die": self = .die(value["defect"] ?? .null)
            case "Interrupt": self = .interrupt
            default: self = .unknown(value)
            }
        }
    }

    public let causes: [Cause]

    public init(causes: [Cause]) {
        self.causes = causes
    }

    /// The declared error, if the request failed with one.
    public var error: RemoteError? {
        for case let .fail(error) in self.causes { return error }
        return nil
    }

    /// Nothing went wrong: the request was only stopped.
    public var isInterruption: Bool {
        !self.causes.isEmpty && self.causes.allSatisfy { $0 == .interrupt }
    }
}

/// An error a method declares. The fields of each type are in `value`.
public struct RemoteError: Error, Equatable, Sendable {
    public let value: JSONValue

    /// Such as `EnvironmentAuthorizationError`.
    public var type: String? { self.value["_tag"]?.string }
    public var message: String? { self.value["message"]?.string }
    public var code: String? { self.value["code"]?.string }
}
