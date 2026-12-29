import Foundation
import XCTest
@testable import AgentsConnection
import AgentsProtocol
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// A T3 Code server in memory, as strict about proofs, codes, tokens and tickets as 0.1.18, reached without a network.
/// The bodies have the shape of the recorded ones (`AgentsProtocol/Tests/Fixtures/http.json`).
final class FakeServer: Transport, CustomReflectable, @unchecked Sendable {
    static let code = "ABCD2345EFGH"

    let address: String
    let clock: TestClock

    private let lock = NSRecursiveLock()
    private var state = State()

    /// What a test may change at any time.
    struct State {
        var environmentId: String
        var protocolVersion: Int? = 2
        /// Unreachable, as without a network.
        var isDown = false
        /// Takes requests and does not answer them while this is set.
        var isSilent = false
        /// The status of every answer from now on, except to who asks for the environment.
        var failure: (status: Int, body: String)?
        /// The status that answers a WebSocket.
        var webSocketRefusal: Int?
        /// The clock of the server minus that of the device.
        var clockOffset: TimeInterval = 0
        var grantedScopes = ["orchestration:read", "orchestration:operate", "terminal:operate", "review:write", "filesystem:read"]
        var codes: [String: Date] = [:]
        var isSessionRevoked = false
        /// Runs while the server answers `/oauth/token`.
        var onExchange: (@Sendable () -> Void)?

        fileprivate var sessions: [String: Session] = [:]
        fileprivate var tickets: [String: String] = [:]
        fileprivate var seenProofs: Set<String> = []
        fileprivate var tokenCount = 0

        /// Every HTTP request and WebSocket, as `POST /oauth/token`.
        var log: [String] = []
        var forms: [[String: String]] = []
        /// All that must not show up in a log.
        var secrets: [String] = [FakeServer.code]
        var sockets: [Socket] = []

        init(environmentId: String = "environment-1") {
            self.environmentId = environmentId
        }
    }

    fileprivate struct Session {
        let keyThumbprint: String
        let end: Date
    }

    init(_ address: String = "https://desk.example:3773", environmentId: String = "environment-1", clock: TestClock) {
        self.address = address
        self.clock = clock
        self.state = State(environmentId: environmentId)
        self.state.codes[Self.code] = clock.now.addingTimeInterval(300)
    }

    var now: State { self.lock.withLock { self.state } }

    func change<Result>(_ change: (inout State) -> Result) -> Result {
        self.lock.withLock { change(&self.state) }
    }

    /// It knows every secret, and a dump of the client leads to it.
    var customMirror: Mirror { Mirror(self, children: []) }

    var link: PairingLink { PairingLink("\(self.address)/pair#token=\(Self.code)")! }

    // MARK: HTTP

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        self.change { $0.log.append(request.description) }
        while self.now.isSilent { try await Task.sleep(nanoseconds: 1_000_000) }
        if self.now.isDown || !request.url.absoluteString.hasPrefix(self.address + "/") { throw URLError(.cannotConnectToHost) }
        return self.change { state in
            let (status, body) = self.answer(request, &state)
            return HTTPResponse(status: status, body: Data(body.utf8))
        }
    }

    private func answer(_ request: HTTPRequest, _ state: inout State) -> (Int, String) {
        if request.url.path == "/.well-known/t3/environment" {
            let version = state.protocolVersion.map { #","orchestrationProtocolVersion":\#($0)"# } ?? ""
            return (200, #"{"environmentId":"\#(state.environmentId)","label":"Desk","serverVersion":"0.1.18"\#(version),"capabilities":{}}"#)
        }
        if let failure = state.failure { return failure }
        switch (request.method, request.url.path) {
        case ("POST", "/oauth/token"): return self.exchange(request, &state)
        case ("POST", "/api/auth/websocket-ticket/rpc"):
            let token = request.headers["Authorization"].flatMap { $0.hasPrefix("DPoP ") ? String($0.dropFirst(5)) : nil } ?? ""
            let proof: (thumbprint: String, id: String)
            switch self.check(request, token: token, &state) {
            case let .failure(reason): return Self.invalid(dpop: reason)
            case let .success(value): proof = value
            }
            guard let session = state.sessions[token] else { return Self.invalid() }
            guard session.keyThumbprint == proof.thumbprint else { return Self.invalid(dpop: "key_mismatch") }
            if state.isSessionRevoked { return Self.invalid(credential: "session_revoked") }
            guard session.end > self.serverNow(state) else { return Self.invalid(credential: "session_expired") }
            let ticket = "ticket-\(UUID().uuidString)"
            state.tickets[ticket] = proof.thumbprint
            state.secrets.append(ticket)
            return (200, #"{"ticket":"\#(ticket)","expiresAt":"2027-01-15T08:00:00.000Z"}"#)
        default:
            return (404, "Not found")
        }
    }

    private func exchange(_ request: HTTPRequest, _ state: inout State) -> (Int, String) {
        var form = URLComponents()
        form.percentEncodedQuery = String(decoding: request.body ?? Data(), as: UTF8.self).replacingOccurrences(of: "+", with: "%20")
        let fields = Dictionary(uniqueKeysWithValues: (form.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        state.forms.append(fields)
        state.onExchange?()

        let thumbprint: String
        switch self.check(request, token: nil, &state) {
        case let .failure(reason): return Self.invalid(dpop: reason)
        case let .success(proof): thumbprint = proof.thumbprint
        }
        let subject = fields["subject_token"] ?? ""
        var scopes = state.grantedScopes
        if fields["subject_token_type"] == "urn:t3:params:oauth:token-type:environment-bootstrap" {
            // Once, and in time.
            guard let end = state.codes.removeValue(forKey: subject), end > self.serverNow(state) else { return Self.invalid() }
            scopes = (fields["scope"]?.split(separator: " ").map(String.init) ?? scopes).filter(scopes.contains)
            guard !scopes.isEmpty else { return (400, #"{"code":"invalid_request","reason":"scope_not_granted"}"#) }
        } else {
            guard let session = state.sessions[subject] else { return Self.invalid() }
            guard session.keyThumbprint == thumbprint else { return Self.invalid(dpop: "key_mismatch") }
            if state.isSessionRevoked { return Self.invalid(credential: "session_revoked") }
        }
        state.tokenCount += 1
        let token = "token-\(state.tokenCount)-\(UUID().uuidString)"
        state.secrets.append(token)
        state.sessions[token] = Session(keyThumbprint: thumbprint, end: self.serverNow(state).addingTimeInterval(3600))
        return (200, """
        {"access_token":"\(token)","issued_token_type":"urn:ietf:params:oauth:token-type:access_token","token_type":"DPoP",\
        "expires_in":3600,"scope":"\(scopes.joined(separator: " "))"}
        """)
    }

    private static func invalid(credential: String? = nil, dpop: String? = nil) -> (Int, String) {
        let details = [("credentialFailureReason", credential), ("dpopFailureReason", dpop)]
            .compactMap { name, value in value.map { #","\#(name)":"\#($0)""# } }.joined()
        return (401, #"{"_tag":"EnvironmentAuthInvalidError","code":"auth_invalid","reason":"invalid_credential"\#(details)}"#)
    }

    private func serverNow(_ state: State) -> Date { self.clock.now.addingTimeInterval(state.clockOffset) }

    // MARK: Proofs

    private struct Refused: Error { let reason: String }

    /// RFC 9449 as the server's `dpop.ts` checks it.
    private func check(_ request: HTTPRequest, token: String?, _ state: inout State) -> ProofResult {
        do {
            let parts = (request.headers["DPoP"] ?? "").split(separator: ".").map(String.init)
            guard parts.count == 3, let signature = Self.data(parts[2]),
                  let header = try Self.json(parts[0]), let payload = try Self.json(parts[1]),
                  header["typ"]?.string == "dpop+jwt", header["alg"]?.string == "ES256",
                  let key = header["jwk"], key["kty"]?.string == "EC", key["crv"]?.string == "P-256", key["d"] == nil,
                  let x = key["x"]?.string, let y = key["y"]?.string, let point = Self.data(x).flatMap({ x in Self.data(y).map { x + $0 } }),
                  let id = payload["jti"]?.string, let date = try payload["iat"]?.decode(Double.self) else { return .failure("invalid_proof") }
            let publicKey = try P256.Signing.PublicKey(rawRepresentation: point)
            guard publicKey.isValidSignature(
                try P256.Signing.ECDSASignature(rawRepresentation: signature),
                for: Data("\(parts[0]).\(parts[1])".utf8)
            ) else { return .failure("invalid_proof") }

            let target = "\(self.address)\(request.url.path)"
            guard payload["htm"]?.string == request.method, payload["htu"]?.string == target else { return .failure("request_mismatch") }
            guard payload["ath"]?.string == token.map({ Self.base64URL(Data(SHA256.hash(data: Data($0.utf8)))) }) else { return .failure("token_mismatch") }
            guard abs(self.serverNow(state).timeIntervalSince1970 - date) <= 300 else { return .failure("time_window") }
            guard state.seenProofs.insert(id).inserted else { return .failure("replay") }
            return .success((x + y, id))
        } catch {
            return .failure("invalid_proof")
        }
    }

    private enum ProofResult {
        case success((thumbprint: String, id: String))
        case failure(String)
    }

    private static func json(_ part: String) throws -> JSONValue? {
        try Self.data(part).map { try JSONValue(parsing: $0) }
    }

    private static func data(_ text: String) -> Data? {
        guard !text.contains("=") else { return nil }
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: WebSockets

    func openWebSocket(_ request: HTTPRequest) -> WebSocketChannel {
        self.change { state in
            state.log.append(request.description)
            let query = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let ticket = query.first { $0.name == "wsTicket" }?.value ?? ""
            let socket = Socket(server: self, sendsParts: query.contains { $0.name == "frameParts" })
            state.sockets.append(socket)
            if state.isDown {
                socket.drop()
            } else if let status = state.webSocketRefusal {
                socket.drop(WebSocketRefusal(status: status))
            } else if query.first(where: { $0.name == "orchestrationProtocol" })?.value != state.protocolVersion.map(String.init) {
                socket.drop(WebSocketRefusal(status: 426))
            } else if case let .success(proof) = self.check(request, token: ticket, &state),
                      state.tickets.removeValue(forKey: ticket) == proof.thumbprint {
                // Taken.
            } else {
                socket.drop(WebSocketRefusal(status: 401))
            }
            return socket
        }
    }

    /// The newest socket, once there are `count`.
    func socket(_ count: Int = 1, file: StaticString = #filePath, line: UInt = #line) async throws -> Socket {
        try await eventually("socket \(count)", file: file, line: line) { self.now.sockets.count >= count }
        return self.now.sockets[count - 1]
    }

    /// One WebSocket, seen from the server. It answers pings; the rest is up to the test.
    final class Socket: WebSocketChannel, @unchecked Sendable {
        struct Dropped: Error {}

        private unowned let server: FakeServer
        private let lock = NSLock()
        private var error: Error?
        private var frames: [Data] = []
        private var reader: CheckedContinuation<Data, Error>?
        private var messages: [JSONValue] = []

        /// Whether the client asked for large frames in parts.
        let sendsParts: Bool

        init(server: FakeServer, sendsParts: Bool) {
            self.server = server
            self.sendsParts = sendsParts
        }

        var isOpen: Bool { self.lock.withLock { self.error == nil } }
        /// Whether the client has read everything and waits for more.
        var isDrained: Bool { self.lock.withLock { self.frames.isEmpty && self.reader != nil } }
        /// All that the client sent, except pings.
        var received: [JSONValue] { self.lock.withLock { self.messages.filter { $0["_tag"]?.string != "Ping" } } }
        var pingCount: Int { self.lock.withLock { self.messages.count { $0["_tag"]?.string == "Ping" } } }

        /// Request number `count` on this socket.
        func request(_ count: Int = 1, file: StaticString = #filePath, line: UInt = #line) async throws -> (id: String, tag: String, payload: JSONValue) {
            func requests() -> [JSONValue] { self.received.filter { $0["_tag"]?.string == "Request" } }
            try await eventually("request \(count)", file: file, line: line) { requests().count >= count }
            let request = requests()[count - 1]
            return (request["id"]!.string!, request["tag"]!.string!, request["payload"]!)
        }

        func chunk(_ id: String, _ items: String...) {
            self.emit(#"{"_tag":"Chunk","requestId":"\#(id)","values":[\#(items.joined(separator: ","))]}"#)
        }

        func succeed(_ id: String, _ value: String = "null") {
            self.emit(#"{"_tag":"Exit","requestId":"\#(id)","exit":{"_tag":"Success","value":\#(value)}}"#)
        }

        func fail(_ id: String, _ cause: String) {
            self.emit(#"{"_tag":"Exit","requestId":"\#(id)","exit":{"_tag":"Failure","cause":[\#(cause)]}}"#)
        }

        func emit(_ frame: String) {
            let reader: CheckedContinuation<Data, Error>? = self.lock.withLock {
                guard self.error == nil else { return nil }
                guard let reader = self.reader else {
                    self.frames.append(Data(frame.utf8))
                    return nil
                }
                self.reader = nil
                return reader
            }
            reader?.resume(returning: Data(frame.utf8))
        }

        func drop(_ error: Error = Dropped()) {
            let reader: CheckedContinuation<Data, Error>? = self.lock.withLock {
                guard self.error == nil else { return nil }
                self.error = error
                defer { self.reader = nil }
                return self.reader
            }
            reader?.resume(throwing: error)
        }

        func send(_ text: String) async throws {
            let message = try JSONValue(parsing: Data(text.utf8))
            let isSilent = self.server.now.isSilent
            try self.lock.withLock {
                if let error = self.error { throw error }
                self.messages.append(message)
            }
            if message["_tag"]?.string == "Ping", !isSilent { self.emit(#"{"_tag":"Pong"}"#) }
        }

        func receive() async throws -> Data {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let result: Result<Data, Error>? = self.lock.withLock {
                        if !self.frames.isEmpty { return .success(self.frames.removeFirst()) }
                        if let error = self.error { return .failure(error) }
                        self.reader = continuation
                        return nil
                    }
                    if let result { continuation.resume(with: result) }
                }
            } onCancel: {
                self.close()
            }
        }

        func close() {
            self.drop(CancellationError())
        }
    }
}
