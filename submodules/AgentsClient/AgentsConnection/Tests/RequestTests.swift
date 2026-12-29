import XCTest
@testable import AgentsConnection
import AgentsProtocol

/// Calls and streams, over drops of the connection.
final class RequestTests: XCTestCase {
    private let clock = TestClock()
    private let store = InMemoryCredentialStore()
    private var server: FakeServer!
    private var connection: ServerConnection!

    override func setUp() async throws {
        self.server = FakeServer(clock: self.clock)
        let paired = try await self.server.link.pair(
            as: DeviceDescription(type: .mobile), credentials: self.store, transport: self.server, time: self.clock.source
        )
        self.connection = ServerConnection(server: paired, credentials: self.store, transport: self.server, time: self.clock.source)
    }

    override func tearDown() async throws {
        await self.connection.suspend()
    }

    private func connect(_ count: Int = 1) async throws -> FakeServer.Socket {
        try await eventually("end of the last connection") { await self.connection.state != .connected }
        await self.connection.resume()
        let socket = try await self.server.socket(count)
        try await eventually("connection") { await self.connection.state == .connected }
        return socket
    }

    private func outcome(_ call: Task<String, Error>) async -> String {
        switch await call.result {
        case let .success(answer): return answer
        case let .failure(error): return "\(error)"
        }
    }

    // MARK: Calls

    func testACallGetsItsOwnAnswer() async throws {
        let socket = try await self.connect()
        async let first = self.connection.call(Echo(text: "a"))
        let firstId = try await socket.request(1).id
        async let second = self.connection.call(Echo(text: "b"))
        let request = try await socket.request(2)
        XCTAssertEqual(request.tag, "test.echo")
        XCTAssertEqual(request.payload, json(#"{"text":"b"}"#))
        socket.succeed(request.id, #""B""#)
        socket.succeed(firstId, #""A""#)
        let answers = try await [first, second]
        XCTAssertEqual(answers, ["A", "B"])
    }

    func testACallFailsWithTheErrorOfTheServer() async throws {
        let socket = try await self.connect()
        let connection = self.connection!
        let call = Task { try await connection.call(Echo(text: "a")) }
        socket.fail(try await socket.request().id, #"{"_tag":"Fail","error":{"_tag":"TestError","message":"No"}}"#)
        do {
            _ = try await call.value
            XCTFail("Succeeded")
        } catch {
            XCTAssertEqual((error as? RPCFailure)?.error?.type, "TestError")
        }
    }

    func testACallWithoutAConnectionFailsAtOnce() async throws {
        let connection = self.connection!
        let offline = await self.outcome(Task { try await connection.call(Echo(text: "a")) })
        XCTAssertEqual(offline, "\(CallError.notConnected)")
    }

    /// `AgentsStore` deletes the sessions that are missing from an answer, so a failure must not look like an empty one.
    func testWithoutAnAnswerThereAreNoTitles() async throws {
        let connection = self.connection!
        let ask = { Task { "\(try await connection.call(GetThreadTitles(threadIds: ["a"])).titles)" } }
        let offline = await self.outcome(ask())
        XCTAssertEqual(offline, "\(CallError.notConnected)")

        let socket = try await self.connect()
        let refused = ask()
        socket.fail(try await socket.request(1).id, #"{"_tag":"Fail","error":{"_tag":"TestError","message":"No"}}"#)
        let unreadable = ask()
        socket.succeed(try await socket.request(2).id, #"{"a":null}"#)
        let lost = ask()
        _ = try await socket.request(3)
        socket.drop()
        for call in [refused, unreadable, lost] {
            guard case .failure = await call.result else { return XCTFail("got an answer") }
        }
    }

    /// The command may have been carried out, so sending it again is up to the user.
    func testACallIsNeverSentAgain() async throws {
        let socket = try await self.connect()
        let connection = self.connection!
        let call = Task { try await connection.call(Echo(text: "a")) }
        _ = try await socket.request()
        socket.drop()
        let lost = await self.outcome(call)
        XCTAssertEqual(lost, "\(CallError.connectionLost)")

        let next = try await self.connect(2)
        let later = Task { try await connection.call(Echo(text: "b")) }
        let request = try await next.request()
        XCTAssertEqual(request.payload, json(#"{"text":"b"}"#))
        XCTAssertEqual(next.received.count, 1)
        next.succeed(request.id, #""B""#)
        let answer = await self.outcome(later)
        XCTAssertEqual(answer, "B")
    }

    func testACallThatTheServerDropsAsItStopsIsLost() async throws {
        let socket = try await self.connect()
        let connection = self.connection!
        let call = Task { try await connection.call(Echo(text: "a")) }
        socket.fail(try await socket.request().id, #"{"_tag":"Interrupt","fiberId":1}"#)
        let lost = await self.outcome(call)
        XCTAssertEqual(lost, "\(CallError.connectionLost)")
    }

    func testSuspendEndsACall() async throws {
        let socket = try await self.connect()
        let connection = self.connection!
        let call = Task { try await connection.call(Echo(text: "a")) }
        _ = try await socket.request()
        await connection.suspend()
        let lost = await self.outcome(call)
        XCTAssertEqual(lost, "\(CallError.connectionLost)")
    }

    func testCancellingACallEndsOnlyTheWait() async throws {
        let socket = try await self.connect()
        let connection = self.connection!
        let call = Task { try await connection.call(Echo(text: "a")) }
        let id = try await socket.request().id
        call.cancel()
        let cancelled = await self.outcome(call)
        XCTAssertEqual(cancelled, "\(CancellationError())")
        socket.succeed(id, #""A""#)
        XCTAssertEqual(socket.received.count, 1, "No interrupt: the server finishes what it began")
    }

    // MARK: Streams

    func testAcknowledgesAChunkOnceItsItemsAreHandled() async throws {
        let socket = try await self.connect()
        let items = Reader(self.connection.subscribe { Count(after: nil) })
        async let first = items.next()
        let id = try await socket.request().id
        socket.chunk(id, "1", "2")
        let one = try await first
        XCTAssertEqual(one, 1)
        let two = try await items.next()
        XCTAssertEqual(two, 2)
        XCTAssertEqual(socket.received.count, 1, "The app still handles 2")

        async let third = items.next()
        try await eventually("ack") { socket.received.last == json(#"{"_tag":"Ack","requestId":"\#(id)"}"#) }
        socket.chunk(id, "3")
        let three = try await third
        XCTAssertEqual(three, 3)
        XCTAssertEqual(socket.received.count, 2)
    }

    /// The server sends up to 8 chunks ahead, and each acknowledgement makes room for one.
    func testAcknowledgesEachChunkOfABurst() async throws {
        let socket = try await self.connect()
        let items = Reader(self.connection.subscribe { Count(after: nil) })
        async let first = items.next()
        let id = try await socket.request().id
        for item in 1...3 { socket.chunk(id, "\(item)") }
        _ = try await first
        for acknowledged in 1...2 {
            _ = try await items.next()
            XCTAssertEqual(socket.received.count, 1 + acknowledged)
        }
    }

    /// As the server sends a large snapshot (`socketFrameParts.ts`).
    func testJoinsAFrameThatComesInParts() async throws {
        let socket = try await self.connect()
        XCTAssertTrue(socket.sendsParts)
        let items = Reader(self.connection.subscribe { Count(after: nil) })
        async let first = items.next()
        let id = try await socket.request().id
        socket.emit("\u{1e}" + #"{"_tag":"Chunk","requ"#)
        socket.emit("\u{1e}" + #"estId":"\#(id)","val"#)
        socket.emit(#"ues":[1]}"#)
        socket.chunk(id, "2")
        let one = try await first
        let two = try await items.next()
        XCTAssertEqual([one, two], [1, 2])
    }

    func testAStreamThatTheServerInterruptsOnItsOwnComesBack() async throws {
        let first = try await self.connect()
        let connection = self.connection!
        let items = Task { for try await _ in connection.subscribe({ Count(after: nil) }) {} }
        defer { items.cancel() }
        first.fail(try await first.request().id, #"{"_tag":"Interrupt","fiberId":1}"#)
        try await eventually("end of the connection") { !first.isOpen }
        try await self.clock.pass(2)
        _ = try await self.server.socket(2).request()
    }

    func testEndsWithTheStream() async throws {
        let socket = try await self.connect()
        let connection = self.connection!
        let items = Task { try await connection.subscribe { Count(after: nil) }.reduce(into: []) { $0.append($1) } }
        let id = try await socket.request().id
        socket.chunk(id, "1")
        socket.succeed(id)
        let all = try await items.value
        XCTAssertEqual(all, [1])
    }

    func testThrowsWhatTheServerAnswers() async throws {
        let socket = try await self.connect()
        let connection = self.connection!
        let items = Task { for try await _ in connection.subscribe({ Count(after: nil) }) {} }
        socket.fail(try await socket.request().id, #"{"_tag":"Fail","error":{"_tag":"NotFound"}}"#)
        do {
            try await items.value
            XCTFail("Ended")
        } catch {
            XCTAssertEqual((error as? RPCFailure)?.error?.type, "NotFound")
        }
    }

    func testGoesOnFromTheSavedCursorAfterADrop() async throws {
        let saved = Saved()
        let connection = self.connection!
        let items = Task {
            for try await item in connection.subscribe({ Count(after: await saved.items.last) }) { await saved.append(item) }
        }
        defer { items.cancel() }

        let first = try await self.connect()
        let request = try await first.request()
        XCTAssertEqual(request.payload, json("{}"))
        first.chunk(request.id, "1", "2")
        try await eventually("items") { await saved.items == [1, 2] }
        first.drop()

        let second = try await self.connect(2)
        let again = try await second.request()
        XCTAssertEqual(again.payload, json(#"{"after":2}"#))
        second.chunk(again.id, "3")
        try await eventually("item") { await saved.items == [1, 2, 3] }
        // As the server does when it restarts, before the socket closes.
        second.fail(again.id, #"{"_tag":"Interrupt","fiberId":1}"#)
        second.drop()

        let third = try await self.connect(3)
        let last = try await third.request()
        XCTAssertEqual(last.payload, json(#"{"after":3}"#))
        XCTAssertEqual(third.received.count, 1)
    }

    /// A chunk that the app has not got round to is sent again, because the cursor is from before it.
    func testAsksForTheCursorOnlyWhenEverythingBeforeIsHandled() async throws {
        let socket = try await self.connect()
        let saved = Saved()
        let connection = self.connection!
        let items = Reader(connection.subscribe { Count(after: await saved.items.last) })
        async let first = items.next()
        socket.chunk(try await socket.request().id, "1", "2")
        await saved.append(try await first!)
        socket.drop()
        let next = try await self.connect(2)
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(next.received, [], "2 is still to come")

        let second = try await items.next()
        await saved.append(try XCTUnwrap(second))
        async let third = items.next()
        let request = try await next.request()
        XCTAssertEqual(request.payload, json(#"{"after":2}"#))
        next.chunk(request.id, "3")
        let three = try await third
        XCTAssertEqual(three, 3)
    }

    func testWaitsForTheConnection() async throws {
        let connection = self.connection!
        let first = Task { try await connection.subscribe { Count(after: nil) }.first { _ in true } }
        try await Task.sleep(nanoseconds: 20_000_000)
        let socket = try await self.connect()
        socket.chunk(try await socket.request().id, "1")
        let one = try await first.value
        XCTAssertEqual(one, 1)
    }

    func testTellsTheServerToStopWhenNobodyListensAnyMore() async throws {
        let socket = try await self.connect()
        let connection = self.connection!
        // By leaving the loop, and by cancelling the task.
        let left = Task { try await connection.subscribe { Count(after: nil) }.first { _ in true } }
        let leftId = try await socket.request(1).id
        socket.chunk(leftId, "1")
        _ = try await left.value
        try await eventually("interrupt") { socket.received.last == json(#"{"_tag":"Interrupt","requestId":"\#(leftId)"}"#) }

        let cancelled = Task { for try await _ in connection.subscribe({ Count(after: nil) }) {} }
        let cancelledId = try await socket.request(2).id
        cancelled.cancel()
        try await eventually("interrupt") { socket.received.last == json(#"{"_tag":"Interrupt","requestId":"\#(cancelledId)"}"#) }
    }
}

/// A stream that does not exist.
private struct Count: RPCStream {
    typealias Item = Int
    static let tag = "test.count"

    let after: Int?
}

private actor Saved {
    private(set) var items: [Int] = []

    func append(_ item: Int) { self.items.append(item) }
}

/// Lets a test wait for the next item and act as the server meanwhile.
private final class Reader: @unchecked Sendable {
    private var iterator: Subscription<Count>.Iterator

    init(_ items: Subscription<Count>) {
        self.iterator = items.makeAsyncIterator()
    }

    func next() async throws -> Int? { try await self.iterator.next() }
}

private func json(_ text: String) -> JSONValue {
    try! JSONValue(parsing: Data(text.utf8))
}
