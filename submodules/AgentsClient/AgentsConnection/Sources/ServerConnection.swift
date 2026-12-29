import AgentsProtocol
import Foundation

/// The connection to one server, kept up from `resume()` to `suspend()`. It is the only thing that reconnects to that
/// server: make one per server, and leave retrying to it.
public actor ServerConnection {
    public enum State: Hashable, Sendable {
        case connecting
        case connected
        /// Not connected, because of the error. Tries again by itself. Nil means that it was not asked to connect.
        case offline(ServerError?)
        /// The server does not know this device any more. Waits for a new pairing, and then `resume()`.
        case needsPairing
        /// The server speaks this version of the protocol, and not ours. Waits for `resume()`.
        case unsupportedServer(protocolVersion: Int?)
    }

    public nonisolated let server: PairedServer

    public private(set) var state: State = .offline(nil) {
        didSet {
            guard self.state != oldValue else { return }
            for observer in self.observers.values { observer.yield(self.state) }
        }
    }

    private let credentials: CredentialStore
    private let transport: Transport
    private let time: TimeSource
    private var observers: [UUID: AsyncStream<State>.Continuation] = [:]
    /// Tries to connect, serves the connection, waits, and starts over. Its steps do nothing once it is cancelled.
    private var loop: Task<Void, Never>?
    /// Ends the wait for the next attempt.
    private var wakeUp = Promise<Void>()
    /// Only while `connected`.
    private var session: RPCSession?
    private var sessionOpened = Promise<Void>()
    private var connectedSince: Date?

    public init(server: PairedServer, credentials: CredentialStore, transport: Transport = URLSessionTransport()) {
        self.init(server: server, credentials: credentials, transport: transport, time: TimeSource())
    }

    init(server: PairedServer, credentials: CredentialStore, transport: Transport, time: TimeSource) {
        self.server = server
        self.credentials = credentials
        self.transport = transport
        self.time = time
    }

    /// The state now, and then each new one. Who is slow gets only the latest.
    public var states: AsyncStream<State> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            let id = UUID()
            continuation.yield(self.state)
            continuation.onTermination = { [weak self] _ in
                Task { [weak self] in await self?.removeObserver(id) }
            }
            self.observers[id] = continuation
        }
    }

    private func removeObserver(_ id: UUID) {
        self.observers[id] = nil
    }

    // MARK: Connecting

    /// Connects. Call it also when the app comes to the front, when the network changed and when the user asks to try
    /// again: it checks a connection that is up, replaces it only if the server does not answer, and otherwise tries to
    /// connect at once.
    public func resume() {
        guard self.loop != nil else {
            self.loop = Task { await self.run() }
            return
        }
        self.wakeUp.resolve()
        if let session = self.session {
            Task {
                do {
                    try await session.check(within: 3)
                } catch {
                    await session.close()
                }
            }
        }
    }

    /// Disconnects and stays so, as an app in the background must. Subscriptions wait for `resume()`.
    public func suspend() async {
        self.loop?.cancel()
        self.loop = nil
        self.wakeUp = Promise()
        let session = self.session
        self.session = nil
        self.state = .offline(nil)
        await session?.close()
    }

    private func run() async {
        var failures = 0
        while !Task.isCancelled {
            self.state = .connecting
            self.connectedSince = nil
            let problem = await self.connect()
            guard !Task.isCancelled else { return }

            // A connection that never lasts must not be retried as eagerly as one that dropped after a while.
            if let since = self.connectedSince, self.time.now().timeIntervalSince(since) > 30 { failures = 0 }
            failures += 1
            var delay: TimeInterval?
            switch problem {
            case .credentialRejected: self.state = .needsPairing
            case let .unsupportedVersion(version): self.state = .unsupportedServer(protocolVersion: version)
            default:
                self.state = .offline(problem)
                let longest = min(60, pow(2, Double(failures)))
                delay = longest / 2 * (1 + self.time.random())
            }
            if await self.isWoken(within: delay) { failures = 0 }
        }
    }

    /// Nil waits for as long as it takes.
    private func isWoken(within seconds: TimeInterval?) async -> Bool {
        let wakeUp = self.wakeUp
        do {
            if let seconds {
                try await self.time.withTimeout(seconds) { try await wakeUp.value() }
            } else {
                try await wakeUp.value()
            }
        } catch {
            return false
        }
        if !Task.isCancelled { self.wakeUp = Promise() }
        return true
    }

    /// One attempt, and the connection if there is one. Returns when that has ended.
    private func connect() async -> ServerError {
        do {
            let request = try await self.signIn()
            try Task.checkCancellation()
            let session = RPCSession(channel: self.transport.openWebSocket(request), time: self.time)
            do {
                try await withThrowingTaskGroup(of: Never.self) { group in
                    group.addTask { try await session.readFrames() }
                    group.addTask {
                        // Before that, nobody knows whether the server took the socket.
                        try await session.check(within: 15)
                        try await self.serve(session)
                        try await session.keepAlive()
                    }
                    defer { group.cancelAll() }
                    try await group.next()
                }
            } catch {
                if self.session === session { self.session = nil }
                await session.close()
                throw error
            }
            return .unreachable
        } catch let error as ServerError {
            return error
        } catch let refusal as WebSocketRefusal {
            return refusal.status == 426 ? .unsupportedVersion(nil) : .refused(status: refusal.status, reason: nil)
        } catch {
            return .unreachable
        }
    }

    private func serve(_ session: RPCSession) throws {
        try Task.checkCancellation()
        self.session = session
        self.connectedSince = self.time.now()
        self.state = .connected
        self.sessionOpened.resolve()
        self.sessionOpened = Promise()
    }

    /// The request that opens the WebSocket.
    private func signIn() async throws -> HTTPRequest {
        let api = ServerAPI(address: self.server.address, transport: self.transport, time: self.time)
        guard try await api.environment().environmentId == self.server.id.description else { throw ServerError.anotherServer }
        guard var credentials = try self.storedCredentials() else { throw ServerError.credentialRejected }
        // Each renewal also gives the session another 30 days.
        if credentials.expiresAt.timeIntervalSince(self.time.now()) < 60 {
            credentials = try await self.renew(credentials, api)
        }
        do {
            return try await api.webSocketRequest(credentials)
        } catch is ServerAPI.SessionExpired {
            // Sooner than this device's clock says.
            return try await api.webSocketRequest(self.renew(credentials, api))
        }
    }

    private func renew(_ credentials: ServerCredentials, _ api: ServerAPI) async throws -> ServerCredentials {
        let token: AccessToken
        do {
            token = try await api.accessToken(AccessTokenRequest(.accessToken(credentials.accessToken)), key: credentials.key)
        } catch is ServerAPI.SessionExpired {
            throw ServerError.credentialRejected
        }
        let renewed = ServerCredentials(key: credentials.key, token: token, now: self.time.now())
        // Meanwhile the user may have paired again or removed the server. If saving fails, the next attempt renews the old
        // token again, which the server allows.
        if try self.storedCredentials() == credentials {
            try? self.credentials.setCredentials(renewed, for: self.server.id)
        }
        return renewed
    }

    private func storedCredentials() throws -> ServerCredentials? {
        do {
            return try self.credentials.credentials(for: self.server.id)
        } catch {
            throw ServerError.credentialsUnavailable
        }
    }

    // MARK: Requests

    /// Asks once. A call is never sent again by itself, also not after a reconnect: a command could be carried out twice.
    /// Cancelling the task ends the wait, not the work of the server.
    ///
    /// Throws `CallError`, an `RPCFailure` of the server, or a `DecodingError`.
    public func call<Call: RPCCall>(_ request: Call) async throws -> Call.Response {
        guard let session = self.session else { throw CallError.notConnected }
        let exit: RPCExit
        do {
            exit = try await session.call(request)
        } catch is RPCSession.Lost {
            throw CallError.connectionLost
        }
        // Not stopped by us, so the server is shutting down.
        if case let .failure(failure) = exit, failure.isInterruption { throw CallError.connectionLost }
        return try Call.response(from: exit)
    }

    /// Follows a stream across reconnects and `suspend()`. See `Subscription`.
    ///
    /// `request` is asked for a new request each time the stream has to start again, so take the cursor of the saved state
    /// there. By then everything from before has been handled.
    public nonisolated func subscribe<Request: RPCStream>(
        _ request: @escaping @Sendable () async throws -> Request
    ) -> Subscription<Request> {
        Subscription(connection: self, request: request)
    }

    /// Waits for a session other than `lost`.
    fileprivate func openSession(after lost: RPCSession?) async throws -> RPCSession {
        while true {
            if let session = self.session, session !== lost { return session }
            try await self.sessionOpened.value()
        }
    }
}

public enum CallError: Error, Hashable, Sendable {
    /// Nothing was sent.
    case notConnected
    /// The connection ended before the answer. The server may or may not have carried out the call.
    case connectionLost
}

/// The items of a stream. Asking for the next item means that the last one is handled: only then does the server send more,
/// and only then does a lost stream start again. So save an item, and the cursor with it, before going on to the next.
///
/// Ends if the server ends the stream. Throws an `RPCFailure` if it refuses it, a `DecodingError` for a snapshot that cannot
/// be read, and what `request` throws. A lost connection is none of these. Nothing is asked of the server before the first
/// item is, and once the loop over it is left, the server is told to stop.
public struct Subscription<Request: RPCStream>: AsyncSequence, Sendable {
    public typealias Element = Request.Item

    fileprivate let connection: ServerConnection
    fileprivate let request: @Sendable () async throws -> Request

    public func makeAsyncIterator() -> Iterator {
        Iterator(subscription: self)
    }

    public struct Iterator: AsyncIteratorProtocol {
        fileprivate let subscription: Subscription
        private var items: ArraySlice<JSONValue> = []
        private var stream: Stream?
        private var lost: RPCSession?
        private var isFinished = false

        fileprivate init(subscription: Subscription) {
            self.subscription = subscription
        }

        public mutating func next() async throws -> Request.Item? {
            do {
                while !self.isFinished {
                    if let item = self.items.popFirst() { return try Request.item(from: item) }
                    try await self.load()
                }
                return nil
            } catch {
                self.isFinished = true
                self.stream = nil
                throw error
            }
        }

        private mutating func load() async throws {
            do {
                if let stream = self.stream {
                    if let items = try await stream.session.nextItems(of: stream.id) {
                        self.items = items[...]
                    } else {
                        self.isFinished = true
                    }
                } else {
                    let session = try await self.subscription.connection.openSession(after: self.lost)
                    let request = try await self.subscription.request()
                    self.lost = session
                    self.stream = Stream(session: session, id: try await session.open(request))
                }
            } catch is RPCSession.Lost {
                self.stream = nil
            }
        }
    }

    /// Stops the stream when the iterator is gone.
    private final class Stream: Sendable {
        let session: RPCSession
        let id: RequestId

        init(session: RPCSession, id: RequestId) {
            self.session = session
            self.id = id
        }

        deinit {
            let (session, id) = (self.session, self.id)
            Task { await session.stop(id) }
        }
    }
}
