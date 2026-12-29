import XCTest
import AgentsConnection
#if canImport(Glibc)
import Glibc
#else
import Darwin
#endif

/// Over real sockets on this machine, because `URLSession` follows redirects by itself unless told otherwise.
final class URLSessionTransportTests: XCTestCase {
    /// A redirect could lead from https to http, or to another host, with the pairing code or a token in the request.
    func testNeverFollowsARedirect() async throws {
        let other = try LocalServer { _ in "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{}" }
        let transport = URLSessionTransport()
        for status in [301, 302, 303, 307, 308] {
            let server = try LocalServer { _ in
                "HTTP/1.1 \(status) Moved\r\nLocation: http://127.0.0.1:\(other.port)/stolen\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            }
            for method in ["GET", "POST"] {
                let response = try await transport.send(HTTPRequest(
                    method: method,
                    url: URL(string: "http://127.0.0.1:\(server.port)/oauth/token")!,
                    headers: ["Authorization": "DPoP token"],
                    body: method == "POST" ? Data("subject_token=code".utf8) : nil
                ))
                XCTAssertEqual(response.status, status)
            }
            XCTAssertEqual(server.requests, ["GET /oauth/token HTTP/1.1", "POST /oauth/token HTTP/1.1"])
        }
        XCTAssertEqual(other.requests, [])
    }
}

/// Answers each connection to a free port of this machine once. Stays until the process ends: a thread still waiting on a
/// closed socket could get the connections of the next one, which has the same number.
private final class LocalServer: @unchecked Sendable {
    struct Failure: Error {}

    let port: UInt16
    private let lock = NSLock()
    private var firstLines: [String] = []

    /// The first line of each request.
    var requests: [String] { self.lock.withLock { self.firstLines } }

    init(answer: @escaping @Sendable (_ request: String) -> String) throws {
        #if canImport(Glibc)
        let listener = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #else
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        #endif
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = in_addr_t(0x7f00_0001).bigEndian
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isListening = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, size) == 0 && listen(listener, 8) == 0 && getsockname(listener, $0, &size) == 0
            }
        }
        guard isListening else { throw Failure() }
        self.port = UInt16(bigEndian: address.sin_port)
        Thread.detachNewThread {
            while true {
                let connection = accept(listener, nil, nil)
                guard connection >= 0 else { return }
                var request = ""
                var buffer = [UInt8](repeating: 0, count: 4096)
                // The head, and the short body that says where it ends.
                while !request.contains("\r\n\r\n") || (request.hasPrefix("POST") && !request.hasSuffix("code")) {
                    let count = recv(connection, &buffer, buffer.count, 0)
                    guard count > 0 else { break }
                    request += String(decoding: buffer[..<count], as: UTF8.self)
                }
                self.note(request)
                let bytes = Array(answer(request).utf8)
                _ = send(connection, bytes, bytes.count, 0)
                close(connection)
            }
        }
    }

    private func note(_ request: String) {
        self.lock.withLock { self.firstLines.append(request.components(separatedBy: "\r\n")[0]) }
    }
}
