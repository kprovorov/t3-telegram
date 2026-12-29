import XCTest
@testable import AgentsConnection
import AgentsProtocol

final class PairingTests: XCTestCase {
    private let clock = TestClock()
    private let store = InMemoryCredentialStore()
    private var server: FakeServer!

    override func setUp() {
        self.server = FakeServer(clock: self.clock)
    }

    private func pair(_ link: PairingLink? = nil, store: CredentialStore? = nil) async throws -> PairedServer {
        try await (link ?? self.server.link).pair(
            as: DeviceDescription(label: "My phone", type: .mobile, os: "iOS"),
            credentials: store ?? self.store,
            transport: self.server,
            time: self.clock.source
        )
    }

    private func assertPairing(fails expected: ServerError, store: CredentialStore? = nil, file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await self.pair(store: store)
            XCTFail("Paired", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? ServerError, expected, file: file, line: line)
        }
    }

    func testTradesTheCodeForCredentialsOfThisServer() async throws {
        let paired = try await self.pair()
        XCTAssertEqual(paired, PairedServer(id: "environment-1", label: "Desk", address: self.server.link.address))
        let credentials = try XCTUnwrap(self.store.credentials(for: "environment-1"))
        XCTAssertEqual(credentials.expiresAt, self.clock.now.addingTimeInterval(3600))
        XCTAssertTrue(self.server.now.secrets.contains(credentials.accessToken.value))
    }

    func testAsksOnlyForWhatTheAppUsesAndTellsWhichDeviceItIs() async throws {
        _ = try await self.pair()
        let form = try XCTUnwrap(self.server.now.forms.first)
        XCTAssertEqual(form["scope"], "orchestration:read orchestration:operate filesystem:read")
        XCTAssertEqual(form["client_label"], "My phone")
        XCTAssertEqual(form["client_device_type"], "mobile")
        XCTAssertEqual(form["client_os"], "iOS")
    }

    /// Whoever reads the code on the way could use it first.
    func testSendsNothingUnencryptedUnlessAllowedTo() async throws {
        let server = FakeServer("http://192.168.1.20:3773", clock: self.clock)
        let device = DeviceDescription(type: .mobile)
        do {
            _ = try await server.link.pair(as: device, credentials: self.store, transport: server)
            XCTFail("Paired")
        } catch {
            XCTAssertEqual(error as? ServerError, .unencryptedConnection)
        }
        XCTAssertEqual(server.now.log, [], "Not even a question about the server")

        let paired = try await server.link.pair(
            as: device, credentials: self.store, allowingUnencryptedConnection: true, transport: server, time: self.clock.source
        )
        XCTAssertEqual(paired.address, server.link.address)
    }

    func testNeedsNoPermissionForAServerOnThisDevice() async throws {
        let server = FakeServer("http://127.0.0.1:3773", clock: self.clock)
        _ = try await server.link.pair(as: DeviceDescription(type: .desktop), credentials: self.store, transport: server, time: self.clock.source)
        XCTAssertNotNil(self.store.credentials(for: "environment-1"))
    }

    func testRefusesAnExpiredCode() async {
        self.clock.advance(301)
        await self.assertPairing(fails: .credentialRejected)
        XCTAssertNil(self.store.credentials(for: "environment-1"))
    }

    func testRefusesACodeThatWasUsed() async throws {
        _ = try await self.pair()
        let credentials = self.store.credentials(for: "environment-1")
        await self.assertPairing(fails: .credentialRejected)
        XCTAssertEqual(self.store.credentials(for: "environment-1"), credentials, "The first pairing still stands")
    }

    func testDoesNotSpendTheCodeOnAServerItCannotTalkTo() async {
        for version in [1, 3, nil] {
            self.server.change { $0.protocolVersion = version }
            await self.assertPairing(fails: .unsupportedVersion(version))
        }
        XCTAssertFalse(self.server.now.codes.isEmpty)
    }

    func testDoesNotSpendTheCodeIfTheCredentialsCannotBeSaved() async {
        await self.assertPairing(fails: .credentialsUnavailable, store: LockedStore())
        XCTAssertFalse(self.server.now.codes.isEmpty)
    }

    func testRefusesACodeThatDoesNotLetItReadSessions() async {
        self.server.change { $0.grantedScopes = ["filesystem:read"] }
        await self.assertPairing(fails: .accessNotGranted)
        XCTAssertNil(self.store.credentials(for: "environment-1"))
    }

    func testRefusesACodeForSomethingElseEntirely() async {
        self.server.change { $0.grantedScopes = ["access:read"] }
        await self.assertPairing(fails: .accessNotGranted)
    }

    func testSaysThatTheClockIsWrong() async {
        self.server.change { $0.clockOffset = 400 }
        await self.assertPairing(fails: .wrongClock)
    }

    func testSaysThatNothingAnswers() async {
        self.server.change { $0.isDown = true }
        await self.assertPairing(fails: .unreachable)
    }

    func testGivesUpOnAServerThatNeverAnswers() async throws {
        self.server.change { $0.isSilent = true }
        async let pairing: Void = self.assertPairing(fails: .unreachable)
        try await self.clock.pass(15)
        await pairing
    }

    func testPassesOnAnotherRefusal() async {
        self.server.change { $0.failure = (500, #"{"code":"internal_error","reason":"database_unavailable"}"#) }
        await self.assertPairing(fails: .refused(status: 500, reason: "database_unavailable"))
        self.server.change { $0.failure = (502, "<html>Bad gateway</html>") }
        await self.assertPairing(fails: .refused(status: 502, reason: nil))
    }

    func testEachPairingHasItsOwnKey() async throws {
        let other = FakeServer("https://other.example", environmentId: "environment-2", clock: self.clock)
        _ = try await self.pair()
        _ = try await other.link.pair(as: DeviceDescription(type: .mobile), credentials: self.store, transport: other, time: self.clock.source)
        let keys = try ["environment-1", "environment-2"].map { try XCTUnwrap(self.store.credentials(for: ServerId($0))).key }
        XCTAssertNotEqual(keys[0], keys[1])
    }

    func testCredentialsSurviveStorageAndStayOutOfLogs() async throws {
        _ = try await self.pair()
        let credentials = try XCTUnwrap(self.store.credentials(for: "environment-1"))
        let stored = try credentials.dataToStore()
        XCTAssertEqual(try ServerCredentials(stored: stored), credentials)

        let key = try XCTUnwrap(try JSONValue(parsing: stored)["key"]?.string)
        for secret in [credentials.accessToken.value, key] { XCTAssertFalse(dumped(credentials).contains(secret)) }
    }
}

struct LockedStore: CredentialStore {
    struct Locked: Error {}

    func credentials(for _: ServerId) throws -> ServerCredentials? { throw Locked() }
    func setCredentials(_: ServerCredentials?, for _: ServerId) throws { throw Locked() }
}
