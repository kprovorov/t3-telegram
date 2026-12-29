import AgentsProtocol
import Foundation

/// The network, as this module needs it. `URLSessionTransport` is the real one.
public protocol Transport: Sendable {
    /// Any answer of the server is a response, whatever its status; throws only if there was none. Must not follow
    /// redirects: a proof is good for one address, and tokens and codes are not for others.
    func send(_ request: HTTPRequest) async throws -> HTTPResponse

    /// Starts to open a WebSocket. The first `send` or `receive` tells how that went.
    func openWebSocket(_ request: HTTPRequest) -> WebSocketChannel
}

/// One WebSocket. Pending calls end with an error when the channel is closed.
public protocol WebSocketChannel: Sendable {
    func send(_ text: String) async throws
    /// The next message. Throws `WebSocketRefusal` if the server answered the request to open with an HTTP status instead.
    /// Cancelling the task closes the channel.
    func receive() async throws -> Data
    func close()
}

/// The server answered with this HTTP status instead of opening the WebSocket.
public struct WebSocketRefusal: Error, Equatable {
    public let status: Int

    public init(status: Int) {
        self.status = status
    }
}

/// The URL, headers and body may hold tokens, codes and tickets, so it prints as its method and path only.
public struct HTTPRequest: Sendable, CustomStringConvertible, CustomReflectable {
    public var method: String
    /// `http` or `https`, for a WebSocket too.
    public var url: URL
    public var headers: [String: String]
    public var body: Data?

    public init(method: String, url: URL, headers: [String: String] = [:], body: Data? = nil) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
    }

    public var description: String { "\(self.method) \(self.url.path)" }
    public var customMirror: Mirror { Mirror(self, children: []) }
}

/// Prints as its status only.
public struct HTTPResponse: Sendable, CustomStringConvertible, CustomReflectable {
    public var status: Int
    public var body: Data

    public init(status: Int, body: Data) {
        self.status = status
        self.body = body
    }

    public var description: String { "HTTP \(self.status)" }
    public var customMirror: Mirror { Mirror(self, children: []) }
}
