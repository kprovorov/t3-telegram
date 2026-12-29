import AgentsProtocol
import Foundation

/// The calls and streams on one open WebSocket. It ends with the socket; `ServerConnection` then makes another one.
actor RPCSession {
    /// The socket, or only this stream on it, is gone. The next session can bring it back.
    struct Lost: Error {}

    private struct OpenStream {
        var chunks: [[JSONValue]] = []
        /// The server sends the next chunk only after an answer to the last one.
        var isAckDue = false
        var exit: RPCExit?
        /// Resolved, and replaced, whenever one of the above changes.
        var news = Promise<Void>()
    }

    private let channel: WebSocketChannel
    private let time: TimeSource
    private var isClosed = false
    private var lastId = 0
    private var frameCount = 0
    private var nextFrame = Promise<Void>()
    private var calls: [RequestId: Promise<RPCExit>] = [:]
    private var streams: [RequestId: OpenStream] = [:]

    init(channel: WebSocketChannel, time: TimeSource) {
        self.channel = channel
        self.time = time
    }

    // MARK: The socket

    /// Handles what comes in, until the socket fails.
    nonisolated func readFrames() async throws -> Never {
        while true {
            let frame = try await self.channel.receive()
            // Here and not in the actor, because a large snapshot takes a while.
            try await self.handle(ServerMessage.decode(frame: frame))
        }
    }

    /// Asks for a sign of life. Any frame is one.
    func check(within seconds: TimeInterval) async throws {
        let nextFrame = self.nextFrame
        let ping = try ClientMessage.ping()
        // Not waited for: sending can hang as long as the network does. If it fails, so does reading, which tells why.
        Task { [channel] in try? await channel.send(ping) }
        try await self.time.withTimeout(seconds) { try await nextFrame.value() }
    }

    /// Throws once the server has been silent for too long. A network that is gone does not close a socket.
    func keepAlive() async throws -> Never {
        while true {
            let frameCount = self.frameCount
            try await self.time.sleep(15)
            if self.frameCount == frameCount { try await self.check(within: 15) }
        }
    }

    func close() {
        guard !self.isClosed else { return }
        self.isClosed = true
        self.channel.close()
        for answer in self.calls.values { answer.resolve(.failure(Lost())) }
        for stream in self.streams.values { stream.news.resolve() }
    }

    private func handle(_ messages: [ServerMessage]) throws {
        self.frameCount += 1
        self.nextFrame.resolve()
        self.nextFrame = Promise()
        for message in messages {
            switch message {
            case let .chunk(id, items):
                self.updateStream(id) { $0.chunks.append(items) }
            case let .exit(id, exit):
                self.calls[id]?.resolve(.success(exit))
                self.updateStream(id) { $0.exit = exit }
            case .defect:
                throw Lost()
            case .pong, .unknown:
                break
            }
        }
    }

    private func send(_ frame: String) async throws {
        guard !self.isClosed else { throw Lost() }
        do {
            try await self.channel.send(frame)
        } catch {
            throw Lost()
        }
    }

    private func newId() -> RequestId {
        self.lastId += 1
        return RequestId(String(self.lastId))
    }

    // MARK: Calls

    func call<Call: RPCCall>(_ request: Call) async throws -> RPCExit {
        let id = self.newId()
        let frame = try ClientMessage.request(id: id, request)
        let answer = Promise<RPCExit>()
        self.calls[id] = answer
        defer { self.calls[id] = nil }
        try await self.send(frame)
        return try await answer.value()
    }

    // MARK: Streams

    func open<Stream: RPCStream>(_ request: Stream) async throws -> RequestId {
        let id = self.newId()
        let frame = try ClientMessage.request(id: id, request)
        self.streams[id] = OpenStream()
        try await self.send(frame)
        return id
    }

    /// The items of the next chunk; nil if the stream ended by itself. Asking for them says that the last ones are done
    /// with.
    func nextItems(of id: RequestId) async throws -> [JSONValue]? {
        while true {
            guard !self.isClosed, let stream = self.streams[id] else { throw Lost() }
            if let items = stream.chunks.first {
                self.streams[id]?.chunks.removeFirst()
                self.streams[id]?.isAckDue = true
                return items
            }
            if let exit = stream.exit {
                self.streams[id] = nil
                switch exit {
                case .success: return nil
                // Not by us, so the server is shutting down.
                case let .failure(failure) where failure.isInterruption: throw Lost()
                case let .failure(failure): throw failure
                }
            }
            if stream.isAckDue {
                self.streams[id]?.isAckDue = false
                try await self.send(ClientMessage.ack(id))
            } else {
                try await stream.news.value()
            }
        }
    }

    /// The server goes on with a stream nobody reads, and counts it as somebody looking at the session.
    func stop(_ id: RequestId) async {
        guard let stream = self.streams.removeValue(forKey: id), stream.exit == nil else { return }
        try? await self.send(ClientMessage.interrupt(id))
    }

    private func updateStream(_ id: RequestId, _ update: (inout OpenStream) -> Void) {
        guard var stream = self.streams[id] else { return }
        let news = stream.news
        stream.news = Promise()
        update(&stream)
        self.streams[id] = stream
        news.resolve()
    }
}
