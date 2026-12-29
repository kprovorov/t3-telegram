import XCTest
@testable import AgentsConnection
import AgentsProtocol

final class ServerConnectionTests: XCTestCase {
    private let clock = TestClock()
    private let store = InMemoryCredentialStore()
    private var server: FakeServer!
    private var open: [ServerConnection] = []

    override func setUp() {
        self.server = FakeServer(clock: self.clock)
    }

    override func tearDown() async throws {
        for connection in self.open { await connection.suspend() }
    }

    /// Paired, and not connected yet.
    private func paired(with server: FakeServer? = nil, store: CredentialStore? = nil) async throws -> ServerConnection {
        let server = server ?? self.server!
        let paired = try await server.link.pair(
            as: DeviceDescription(type: .mobile), credentials: self.store, transport: server, time: self.clock.source
        )
        let connection = ServerConnection(server: paired, credentials: store ?? self.store, transport: server, time: self.clock.source)
        self.open.append(connection)
        return connection
    }

    private func connected() async throws -> (ServerConnection, FakeServer.Socket) {
        let connection = try await self.paired()
        await connection.resume()
        try await self.expect(connection, .connected)
        return (connection, try await self.server.socket())
    }

    private func expect(_ connection: ServerConnection, _ state: ServerConnection.State, file: StaticString = #filePath, line: UInt = #line) async throws {
        do {
            try await eventually("\(state)", file: file, line: line) { await connection.state == state }
        } catch {
            XCTFail("It is \(await connection.state)", file: file, line: line)
            throw error
        }
    }

    // MARK: Connecting

    func testConnectsWithATicketAndNoTokenInAnyURL() async throws {
        let connection = try await self.paired()
        let before = await connection.state
        XCTAssertEqual(before, .offline(nil))
        let pairingRequests = self.server.now.log.count

        await connection.resume()
        try await self.expect(connection, .connected)
        XCTAssertEqual(Array(self.server.now.log[pairingRequests...]), [
            "GET /.well-known/t3/environment", "POST /api/auth/websocket-ticket/rpc", "GET /ws",
        ])
    }

    func testTellsEachStateToEverybodyWhoWatches() async throws {
        let connection = try await self.paired()
        var first = await connection.states.makeAsyncIterator()
        let atFirst = await first.next()
        XCTAssertEqual(atFirst, .offline(nil))
        await connection.resume()
        try await self.expect(connection, .connected)

        // Whoever comes later hears the state as it is, and whoever is slow hears only the latest.
        var second = await connection.states.makeAsyncIterator()
        let states = [await first.next(), await second.next()]
        XCTAssertEqual(states, [.connected, .connected])
        await connection.suspend()
        let last = [await first.next(), await second.next()]
        XCTAssertEqual(last, [.offline(nil), .offline(nil)])
    }

    func testIsNotConnectedBeforeTheServerSaidSomethingOnTheSocket() async throws {
        let connection = try await self.paired()
        self.server.change { $0.webSocketRefusal = 503 }
        await connection.resume()
        try await self.expect(connection, .offline(.refused(status: 503, reason: nil)))
    }

    func testDoesNotSendItsTokenToAnotherServerAtTheSameAddress() async throws {
        let connection = try await self.paired()
        self.server.change { $0.environmentId = "environment-9"; $0.log = [] }
        await connection.resume()
        try await self.expect(connection, .offline(.anotherServer))
        XCTAssertEqual(self.server.now.log, ["GET /.well-known/t3/environment"])
    }

    /// Not `unsupportedServer`, which would wait for the user although only the network is another one.
    func testAnotherServerOfAnotherVersionIsStillAnotherServer() async throws {
        let connection = try await self.paired()
        self.server.change { $0.environmentId = "environment-9"; $0.protocolVersion = 1 }
        await connection.resume()
        try await self.expect(connection, .offline(.anotherServer))
    }

    // MARK: Retrying

    func testWaitsLongerAfterEachFailureUpToAMinute() async throws {
        let connection = try await self.paired()
        self.server.change { $0.isDown = true; $0.log = [] }
        await connection.resume()
        for (attempt, delay) in [2.0, 4, 8, 16, 32, 60, 60].enumerated() {
            try await self.expect(connection, .offline(.unreachable))
            try await eventually("wait of \(delay) s, not \(self.clock.sleeps)") { self.clock.sleeps == [delay] }
            XCTAssertEqual(self.server.now.log.count, attempt + 1, "One attempt after each wait")
            if attempt == 6 { self.server.change { $0.isDown = false } }
            self.clock.advance(delay)
        }
        try await self.expect(connection, .connected)
    }

    /// So that not all devices of a server that restarts come back at the same moment.
    func testHalfOfTheWaitIsByChance() async throws {
        self.clock.setChance(0)
        let connection = try await self.paired()
        self.server.change { $0.isDown = true }
        await connection.resume()
        for delay in [1.0, 2, 4] { try await self.clock.pass(delay) }
    }

    func testAConnectionThatDropsAtOnceCountsAsAFailureAndOneThatLastedDoesNot() async throws {
        let (connection, first) = try await self.connected()
        first.drop()
        try await self.clock.pass(2)
        try await self.server.socket(2).drop()
        try await self.clock.pass(4)
        try await self.expect(connection, .connected)
        self.clock.advance(31)
        try await self.server.socket(3).drop()
        try await self.clock.pass(2)
        try await self.expect(connection, .connected)
    }

    func testResumeEndsTheWait() async throws {
        let connection = try await self.paired()
        self.server.change { $0.isDown = true }
        await connection.resume()
        try await self.clock.pass(2)
        try await self.clock.pass(4)
        try await eventually("wait of 8 s") { self.clock.sleeps == [8] }

        await connection.resume()
        try await eventually("a new start") { self.clock.sleeps == [2] }
        self.server.change { $0.isDown = false }
        await connection.resume()
        try await self.expect(connection, .connected)
    }

    /// As when the network changed: the old attempt may hang on the network that is gone.
    func testResumeReplacesAnAttemptThatHangs() async throws {
        let connection = try await self.paired()
        self.server.change { $0.isSilent = true; $0.log = [] }
        await connection.resume()
        try await eventually("attempt") { self.server.now.log.count == 1 }
        await connection.resume()
        try await eventually("new attempt") { self.server.now.log.count == 2 }
        self.server.change { $0.isSilent = false }
        try await self.expect(connection, .connected)
        XCTAssertEqual(self.server.now.sockets.count, 1)
    }

    func testAPartOfALargeFrameIsASignOfLife() async throws {
        let (_, socket) = try await self.connected()
        for _ in 1...3 {
            try await eventually("sleep") { self.clock.sleeps == [15] }
            socket.emit("\u{1e}[")
            try await eventually("part") { socket.isDrained }
            try await self.clock.pass(15)
        }
        XCTAssertEqual(socket.pingCount, 1, "The one that opened the connection")
    }

    func testNoticesASilentConnection() async throws {
        let (connection, socket) = try await self.connected()
        try await eventually("sleep") { self.clock.sleeps == [15] }
        let sleepCount = self.clock.sleepCount
        try await self.clock.pass(15)
        try await eventually("ping") { socket.pingCount == 2 }
        try await eventually("answer, and the next sleep") { self.clock.sleepCount == sleepCount + 2 && self.clock.sleeps == [15] }
        try await self.expect(connection, .connected)

        self.server.change { $0.isSilent = true }
        try await self.clock.pass(15)
        try await eventually("another ping") { socket.pingCount == 3 }
        try await self.clock.pass(15)
        try await self.expect(connection, .offline(.unreachable))
        XCTAssertFalse(socket.isOpen)
    }

    func testDoesNotPingAServerThatTalks() async throws {
        let (connection, socket) = try await self.connected()
        try await eventually("sleep") { self.clock.sleeps == [15] }
        async let answer = connection.call(Echo(text: "a"))
        socket.succeed(try await socket.request().id, #""b""#)
        _ = try await answer
        try await self.clock.pass(15)
        try await eventually("sleep") { self.clock.sleeps == [15] }
        XCTAssertEqual(socket.pingCount, 1, "The one that opened the connection")
    }

    func testSurvivesFramesItDoesNotUnderstand() async throws {
        let (connection, socket) = try await self.connected()
        socket.emit(#"{"_tag":"News"}"#)
        socket.chunk("77", "1")
        socket.succeed("77")
        async let answer = connection.call(Echo(text: "a"))
        socket.succeed(try await socket.request().id, #""b""#)
        let text = try await answer
        XCTAssertEqual(text, "b")
    }

    func testADefectEndsTheConnection() async throws {
        let (connection, socket) = try await self.connected()
        socket.emit(#"{"_tag":"Defect","defect":"Bad frame"}"#)
        try await self.expect(connection, .offline(.unreachable))
        XCTAssertFalse(socket.isOpen)
    }

    // MARK: Background and return

    func testStaysDisconnectedInTheBackground() async throws {
        let (connection, socket) = try await self.connected()
        await connection.suspend()
        try await self.expect(connection, .offline(nil))
        XCTAssertFalse(socket.isOpen)
        try await eventually("end of all waits") { self.clock.sleeps.isEmpty }
        self.clock.advance(3600)
        XCTAssertEqual(self.server.now.sockets.count, 1)

        await connection.resume()
        try await self.expect(connection, .connected)
        XCTAssertEqual(self.server.now.sockets.count, 2)
    }

    func testSuspendDuringAnAttemptIsNotOverruledByIt() async throws {
        let connection = try await self.paired()
        self.server.change { $0.isSilent = true }
        await connection.resume()
        try await eventually("attempt") { self.clock.sleeps == [15] }
        await connection.suspend()
        try await eventually("end of the attempt") { self.clock.sleeps.isEmpty }
        try await Task.sleep(nanoseconds: 20_000_000)
        try await self.expect(connection, .offline(nil))
    }

    func testOnReturnKeepsAConnectionThatAnswers() async throws {
        let (connection, socket) = try await self.connected()
        await connection.resume()
        try await eventually("ping") { socket.pingCount == 2 }
        try await eventually("end of the check") { self.clock.sleeps == [15] }
        try await self.expect(connection, .connected)
        XCTAssertTrue(socket.isOpen)
        XCTAssertEqual(self.server.now.sockets.count, 1)
    }

    func testOnReturnReplacesAConnectionThatDoesNotAnswerWithoutAWait() async throws {
        let (connection, socket) = try await self.connected()
        self.server.change { $0.isSilent = true }
        await connection.resume()
        try await eventually("check") { self.clock.sleeps.contains(3) }
        self.server.change { $0.isSilent = false }
        self.clock.advance(3)
        _ = try await self.server.socket(2)
        try await self.expect(connection, .connected)
        XCTAssertFalse(socket.isOpen)
    }

    /// On a slow network a new request takes as long as the answer on the socket.
    func testOnReturnKeepsAConnectionThatAnswersLate() async throws {
        let (connection, socket) = try await self.connected()
        self.server.change { $0.isSilent = true; $0.log = [] }
        await connection.resume()
        try await self.clock.pass(3)
        try await eventually("request beside the socket") { self.server.now.log == ["GET /.well-known/t3/environment"] }
        socket.emit(#"{"_tag":"Pong"}"#)
        try await eventually("pong") { socket.isDrained }
        self.server.change { $0.isSilent = false }
        try await eventually("end of the check") { self.clock.sleeps == [15] }
        try await self.expect(connection, .connected)
        XCTAssertTrue(socket.isOpen)
    }

    func testADropLongAfterAReturnStillWaitsBeforeItRetries() async throws {
        let (connection, socket) = try await self.connected()
        await connection.resume()
        try await eventually("ping") { socket.pingCount == 2 }
        try await eventually("end of the check") { self.clock.sleeps == [15] }
        socket.drop()
        try await self.expect(connection, .offline(.unreachable))
        try await self.clock.pass(2)
        try await self.expect(connection, .connected)
    }

    // MARK: Renewal

    func testRenewsATokenThatIsAboutToExpire() async throws {
        let connection = try await self.paired()
        let paired = try XCTUnwrap(self.store.credentials(for: "environment-1"))
        self.clock.advance(3541)
        await connection.resume()
        try await self.expect(connection, .connected)

        let renewed = try XCTUnwrap(self.store.credentials(for: "environment-1"))
        XCTAssertNotEqual(renewed.accessToken, paired.accessToken)
        XCTAssertEqual(renewed.key, paired.key, "In place: the same session")
        XCTAssertEqual(renewed.expiresAt, self.clock.now.addingTimeInterval(3600))
        XCTAssertNil(self.server.now.forms.last?["scope"], "Asking for scopes could only lose some")
    }

    func testKeepsATokenThatIsStillGood() async throws {
        let connection = try await self.paired()
        self.clock.advance(3500)
        await connection.resume()
        try await self.expect(connection, .connected)
        XCTAssertEqual(self.server.now.forms.count, 1)
    }

    /// The clocks differ by less than the server minds.
    func testRenewsATokenThatExpiredByTheClockOfTheServer() async throws {
        let connection = try await self.paired()
        self.clock.advance(3400)
        self.server.change { $0.clockOffset = 250 }
        await connection.resume()
        try await self.expect(connection, .connected)
        XCTAssertEqual(self.server.now.forms.count, 2)
    }

    func testGoesOnIfTheRenewedTokenCannotBeSaved() async throws {
        let store = ReadOnlyStore(store: self.store)
        let connection = try await self.paired(store: store)
        self.clock.advance(4000)
        for count in 1...2 {
            await connection.resume()
            try await self.expect(connection, .connected)
            XCTAssertEqual(self.server.now.sockets.count, count)
            await connection.suspend()
        }
    }

    func testDoesNotBringBackAServerThatWasRemovedDuringTheRenewal() async throws {
        let connection = try await self.paired()
        self.clock.advance(4000)
        self.server.change { [store] in $0.onExchange = { store.setCredentials(nil, for: "environment-1") } }
        await connection.resume()
        try await self.expect(connection, .connected)
        XCTAssertNil(self.store.credentials(for: "environment-1"))
    }

    // MARK: Pairing again

    func testAsksForANewPairingWhenTheDeviceWasRemovedAndThenGoesOn() async throws {
        let (connection, socket) = try await self.connected()
        self.server.change { $0.isSessionRevoked = true }
        socket.drop()
        try await self.clock.pass(2)
        try await self.expect(connection, .needsPairing)
        try await eventually("no more attempts") { self.clock.sleeps.isEmpty }

        self.server.change {
            $0.isSessionRevoked = false
            $0.codes["WXYZ2345ABCD"] = self.clock.now.addingTimeInterval(300)
        }
        let link = try XCTUnwrap(PairingLink("\(self.server.address)/pair#token=WXYZ2345ABCD"))
        _ = try await link.pair(as: DeviceDescription(type: .mobile), credentials: self.store, transport: self.server, time: self.clock.source)
        await connection.resume()
        try await self.expect(connection, .connected)
    }

    func testAsksForANewPairingWhenRenewalIsRefused() async throws {
        let connection = try await self.paired()
        self.clock.advance(4000)
        self.server.change { $0.isSessionRevoked = true }
        await connection.resume()
        try await self.expect(connection, .needsPairing)
    }

    func testAsksForAPairingWithoutCredentials() async throws {
        let connection = try await self.paired()
        self.store.setCredentials(nil, for: "environment-1")
        await connection.resume()
        try await self.expect(connection, .needsPairing)
    }

    /// As in a Keychain before the first unlock: the pairing is not lost.
    func testTriesAgainIfTheCredentialsCannotBeRead() async throws {
        let connection = try await self.paired(store: LockedStore())
        await connection.resume()
        try await self.expect(connection, .offline(.credentialsUnavailable))
        try await self.clock.pass(2)
        try await self.clock.pass(4)
    }

    func testAWrongClockIsNotALostPairing() async throws {
        let connection = try await self.paired()
        self.server.change { $0.clockOffset = -400 }
        await connection.resume()
        try await self.expect(connection, .offline(.wrongClock))
    }

    // MARK: Server version

    func testStopsAtAServerOfAnotherVersionUntilAsked() async throws {
        let connection = try await self.paired()
        self.server.change { $0.protocolVersion = 3 }
        await connection.resume()
        try await self.expect(connection, .unsupportedServer(protocolVersion: 3))
        try await eventually("no more attempts") { self.clock.sleeps.isEmpty }

        self.server.change { $0.protocolVersion = 2 }
        await connection.resume()
        try await self.expect(connection, .connected)
    }

    /// The server was updated between its description and the socket.
    func testUnderstandsA426() async throws {
        let connection = try await self.paired()
        self.server.change { $0.webSocketRefusal = 426 }
        await connection.resume()
        try await self.expect(connection, .unsupportedServer(protocolVersion: nil))

        self.server.change {
            $0.failure = (426, #"{"code":"orchestration_protocol_incompatible","orchestrationProtocolVersion":4,"requestedProtocolVersion":2}"#)
        }
        await connection.resume()
        try await self.expect(connection, .unsupportedServer(protocolVersion: 4))
    }

    // MARK: Several servers

    func testServersDoNotAffectEachOther() async throws {
        let other = FakeServer("https://other.example:3773", environmentId: "environment-2", clock: self.clock)
        let (first, socket) = try await self.connected()
        let second = try await self.paired(with: other)
        await second.resume()
        try await self.expect(second, .connected)

        async let firstAnswer = first.call(Echo(text: "a"))
        async let secondAnswer = second.call(Echo(text: "b"))
        let otherSocket = try await other.socket()
        otherSocket.succeed(try await otherSocket.request().id, #""from the second""#)
        socket.succeed(try await socket.request().id, #""from the first""#)
        let answers = try await [firstAnswer, secondAnswer]
        XCTAssertEqual(answers, ["from the first", "from the second"])

        self.server.change { $0.isDown = true }
        socket.drop()
        try await self.expect(first, .offline(.unreachable))
        other.change { $0.isSessionRevoked = true }
        try await self.expect(second, .connected)
        self.server.change { $0.isDown = false }
        try await self.clock.pass(2)
        try await self.expect(first, .connected)
        XCTAssertEqual(other.now.sockets.count, 1)
    }

    // MARK: Logs

    func testNothingThatIsPrintedHoldsASecret() async throws {
        let (connection, _) = try await self.connected()
        XCTAssertGreaterThan(self.server.now.secrets.count, 2)
        for text in [dumped(connection), dumped(self.store), dumped(self.server.link)] {
            for secret in self.server.now.secrets { XCTAssertFalse(text.contains(secret), text) }
        }
    }
}

/// A method that does not exist.
struct Echo: RPCCall {
    typealias Response = String
    static let tag = "test.echo"

    let text: String
}

private struct ReadOnlyStore: CredentialStore {
    struct ReadOnly: Error {}

    let store: InMemoryCredentialStore

    func credentials(for server: ServerId) throws -> ServerCredentials? { self.store.credentials(for: server) }
    func setCredentials(_: ServerCredentials?, for _: ServerId) throws { throw ReadOnly() }
}
