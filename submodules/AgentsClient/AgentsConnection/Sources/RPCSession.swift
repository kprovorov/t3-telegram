import AgentsProtocol
import Foundation

/// The calls and streams on one open WebSocket. It ends with the socket; `ServerConnection` then makes another one.
actor RPCSession {
    /// The socket is gone.
    struct Lost: Error {}

    private struct OpenStream {
        var chunks: [[JSONValue]] = []
        /// The server only goes a few chunks ahead of what is acknowledged, and wants an answer to each.
        var isAckDue = false
        var exit: RPCExit?
        /// Resolved, and replaced, whenever one of the above changes.
        var news = Promise<Void>()
    }

    /// Starts each part of a large frame but the last. `ServerAPI.webSocketRequest` asks for parts, as a slow network could
    /// otherwise not be told from a dead one while a snapshot comes in.
    private static let partMark: UInt8 = 0x1e

    private let channel: WebSocketChannel
    private let time: TimeSource
    private var isClosed = false
    private var lastId = 0
    /// Goes up with each sign of life.
    private(set) var frameCount = 0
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
        var parts = Data()
        while true {
            let frame = try await self.channel.receive()
            if frame.first == Self.partMark {
                parts += frame.dropFirst()
                await self.noteFrame()
                continue
            }
            // Here and not in the actor, because a large snapshot takes a while.
            let messages = try ServerMessage.decode(frame: parts + frame)
            parts = Data()
            await self.noteFrame()
            try await self.handle(messages)
        }
    }

    /// Asks for a sign of life. Any frame is one.
    func check(within seconds: TimeInterval) async throws {
        guard !self.isClosed else { throw Lost() }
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
        self.nextFrame.resolve(.failure(Lost()))
        for answer in self.calls.values { answer.resolve(.failure(Lost())) }
        for stream in self.streams.values { stream.news.resolve() }
    }

    private func noteFrame() {
        self.frameCount += 1
        self.nextFrame.resolve()
        self.nextFrame = Promise()
    }

    private func handle(_ messages: [ServerMessage]) throws {
        for message in messages {
            switch message {
            case let .chunk(id, items):
                self.updateStream(id) { $0.chunks.append(items) }
            case let .exit(id, .failure(failure)) where failure.isInterruption && (self.calls[id] != nil || self.streams[id] != nil):
                // Not by us, so the server is stopping.
                throw Lost()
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
            if stream.isAckDue, stream.exit == nil {
                self.streams[id]?.isAckDue = false
                try await self.send(ClientMessage.ack(id))
                continue
            }
            if let items = stream.chunks.first {
                self.streams[id]?.chunks.removeFirst()
                self.streams[id]?.isAckDue = true
                return items
            }
            if let exit = stream.exit {
                self.streams[id] = nil
                switch exit {
                case .success: return nil
                case let .failure(failure): throw failure
                }
            }
            try await stream.news.value()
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
