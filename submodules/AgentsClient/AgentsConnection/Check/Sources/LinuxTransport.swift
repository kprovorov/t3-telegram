#if os(Linux)
import AgentsConnection
import Foundation
import Glibc

/// `URLSession` for HTTP, and a WebSocket of our own (RFC 6455), because the libcurl that Swift brings along on Linux has
/// none. Only for this check: `ws://` to an IPv4 address, such as a server on this machine.
struct LinuxTransport: Transport {
    private let http = URLSessionTransport()

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        try await self.http.send(request)
    }

    func openWebSocket(_ request: HTTPRequest) -> WebSocketChannel {
        LinuxWebSocket(request)
    }
}

private final class LinuxWebSocket: WebSocketChannel, @unchecked Sendable {
    private struct Closed: Error {}

    private let socket = Glibc.socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
    /// Blocking calls get a thread of their own.
    private let reading = DispatchQueue(label: "read")
    private let writing = DispatchQueue(label: "write")
    private var buffer: [UInt8] = []

    init(_ request: HTTPRequest) {
        // Before anything else on it, and nothing is written before it is done.
        self.writing.suspend()
        self.reading.async {
            defer { self.writing.resume() }
            self.opening = Result { try self.open(request) }
        }
    }

    deinit {
        Glibc.close(self.socket)
    }

    private var opening: Result<Void, Error> = .failure(Closed())

    func send(_ text: String) async throws {
        try await self.run(on: self.writing) {
            try self.opening.get()
            try self.writeFrame(1, Array(text.utf8))
        }
    }

    func receive() async throws -> Data {
        try await withTaskCancellationHandler {
            try await self.run(on: self.reading) {
                try self.opening.get()
                return try self.readMessage()
            }
        } onCancel: {
            self.close()
        }
    }

    func close() {
        shutdown(self.socket, Int32(SHUT_RDWR))
    }

    private func run<Value: Sendable>(on queue: DispatchQueue, _ work: @escaping @Sendable () throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: work)) }
        }
    }

    private func open(_ request: HTTPRequest) throws {
        let url = URLComponents(url: request.url, resolvingAgainstBaseURL: false)!
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(url.port ?? 80).bigEndian
        guard url.scheme == "http", inet_pton(AF_INET, url.host!, &address.sin_addr) == 1 else { throw Closed() }
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let status = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(self.socket, $0, size) }
        }
        guard status == 0 else { throw Closed() }

        var headers = request.headers
        headers["Host"] = "\(url.host!):\(url.port ?? 80)"
        headers["Connection"] = "Upgrade"
        headers["Upgrade"] = "websocket"
        headers["Sec-WebSocket-Version"] = "13"
        headers["Sec-WebSocket-Key"] = Data((0..<16).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()
        let lines = ["GET \(url.percentEncodedPath)?\(url.percentEncodedQuery ?? "") HTTP/1.1"] + headers.map { "\($0): \($1)" }
        try self.write(Array((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8))

        var head: [UInt8] = []
        while !head.suffix(4).elementsEqual([13, 10, 13, 10]) { head += try self.read(1) }
        let answer = String(decoding: head, as: UTF8.self).split(separator: " ")
        guard answer.count > 1, let code = Int(answer[1]) else { throw Closed() }
        if code != 101 { throw WebSocketRefusal(status: code) }
    }

    private func readMessage() throws -> Data {
        var message: [UInt8] = []
        while true {
            let head = try self.read(2)
            var count = Int(head[1] & 0x7f)
            if count >= 126 { count = try self.read(count == 126 ? 2 : 8).reduce(0) { $0 << 8 | Int($1) } }
            let payload = try self.read(count)
            switch head[0] & 0x0f {
            case 0, 1, 2:
                message += payload
                if head[0] & 0x80 != 0 { return Data(message) }
            case 9: self.writing.async { try? self.writeFrame(10, payload) }
            case 10: break
            default: throw Closed()
            }
        }
    }

    private func writeFrame(_ kind: UInt8, _ payload: [UInt8]) throws {
        var frame: [UInt8] = [0x80 | kind]
        switch payload.count {
        case ..<126: frame.append(0x80 | UInt8(payload.count))
        case ..<65536: frame += [0x80 | 126, UInt8(payload.count >> 8), UInt8(payload.count & 0xff)]
        default: frame += [0x80 | 127] + (0..<8).reversed().map { UInt8(truncatingIfNeeded: payload.count >> ($0 * 8)) }
        }
        let mask = (0..<4).map { _ in UInt8.random(in: 0...255) }
        try self.write(frame + mask + payload.enumerated().map { $1 ^ mask[$0 % 4] })
    }

    private func read(_ count: Int) throws -> [UInt8] {
        while self.buffer.count < count {
            var part = [UInt8](repeating: 0, count: 65536)
            let received = recv(self.socket, &part, part.count, 0)
            guard received > 0 else { throw Closed() }
            self.buffer += part[..<received]
        }
        defer { self.buffer.removeFirst(count) }
        return Array(self.buffer.prefix(count))
    }

    private func write(_ bytes: [UInt8]) throws {
        var rest = bytes[...]
        while !rest.isEmpty {
            let sent = rest.withUnsafeBytes { Glibc.send(self.socket, $0.baseAddress, $0.count, Int32(MSG_NOSIGNAL)) }
            guard sent > 0 else { throw Closed() }
            rest = rest.dropFirst(sent)
        }
    }
}
#endif
