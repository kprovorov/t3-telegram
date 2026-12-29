import XCTest
import AgentsProtocol

private struct Echo: RPCCall, RPCStream {
    typealias Response = [Int]
    typealias Item = Int
    static let tag = "test.echo"
    var text: String
    var count: Int?
}

final class RPCTests: XCTestCase {
    private let recordings = [
        "server-config", "session-list", "streamed-reply", "approval", "diffs", "interrupt", "failures",
    ]

    func testEveryRecordedServerFrameDecodes() throws {
        for name in self.recordings {
            let messages = try Recording(name).serverMessages()
            XCTAssertFalse(messages.isEmpty, name)
            for case let .unknown(value) in messages {
                XCTFail("\(name): \(value)")
            }
        }
    }

    func testRequestsMatchTheRecordedEnvelope() throws {
        XCTAssertEqual(
            try json(ClientMessage.request(id: "7", Echo(text: "a/b", count: nil))),
            try json(#"{"_tag":"Request","id":"7","tag":"test.echo","payload":{"text":"a/b"},"headers":[]}"#)
        )
    }

    func testControlMessagesMatchTheRecording() throws {
        let config = try Recording("server-config")
        XCTAssertEqual(try json(ClientMessage.ack("1")), config.clientMessages("Ack").first)
        XCTAssertEqual(try json(ClientMessage.interrupt("1")), config.clientMessages("Interrupt").first)
        XCTAssertEqual(try json(ClientMessage.ping()), config.clientMessages("Ping").first)
    }

    func testAFrameHoldsOneMessageOrSeveral() throws {
        let pong = Data(#"{"_tag":"Pong"}"#.utf8)
        let several = Data(#"[{"_tag":"Pong"},{"_tag":"Chunk","requestId":"1","values":[1,2]}]"#.utf8)
        XCTAssertEqual(try ServerMessage.decode(frame: pong), [.pong])
        XCTAssertEqual(try ServerMessage.decode(frame: several), [.pong, .chunk("1", [.integer(1), .integer(2)])])
    }

    func testANumericRequestIdIsTheSameAsItsText() throws {
        let frame = Data(#"{"_tag":"Chunk","requestId":12,"values":[1]}"#.utf8)
        XCTAssertEqual(try ServerMessage.decode(frame: frame), [.chunk("12", [.integer(1)])])
    }

    func testMessagesThisVersionDoesNotKnowAreKept() throws {
        let frame = #"[{"_tag":"Novelty","x":1},{"_tag":"Pong"}]"#
        XCTAssertEqual(try ServerMessage.decode(frame: Data(frame.utf8)), [.unknown(try json(#"{"_tag":"Novelty","x":1}"#)), .pong])
    }

    /// A request must end even if this version cannot tell how.
    func testAnUnreadableMessageDoesNotLoseTheOthers() throws {
        let frame = #"[{"_tag":"Exit","requestId":"1","exit":{"_tag":"Novelty"}},{"_tag":"Chunk","values":[]},{"_tag":"Pong"}]"#
        XCTAssertEqual(try ServerMessage.decode(frame: Data(frame.utf8)), [
            .exit("1", .failure(RPCFailure(causes: [.unknown(try json(#"{"_tag":"Novelty"}"#))]))),
            .unknown(try json(#"{"_tag":"Chunk","values":[]}"#)),
            .pong,
        ])
    }

    func testADefectCarriesWhatTheServerSaid() throws {
        let frame = Data(#"{"_tag":"Defect","defect":"boom"}"#.utf8)
        XCTAssertEqual(try ServerMessage.decode(frame: frame), [.defect(.string("boom"))])
    }

    func testAFrameThatIsNotJSONThrows() {
        XCTAssertThrowsError(try ServerMessage.decode(frame: Data("nope".utf8)))
    }

    func testItemsAndResponsesDecodeToTheTypesOfTheirMethod() throws {
        XCTAssertEqual(try Echo.item(from: .integer(3)), 3)
        XCTAssertEqual(try Echo.response(from: .success(.array([.integer(1)]))), [1])
        XCTAssertThrowsError(try Echo.item(from: .string("three")))
    }

    func testAStreamStoppedByTheClientExitsAsInterrupted() throws {
        let config = try Recording("server-config")
        guard case let .failure(failure) = try config.exit(of: "1") else { return XCTFail("expected a failure") }
        XCTAssertTrue(failure.isInterruption)
        XCTAssertNil(failure.error)
    }

    func testAnExpectedErrorKeepsItsTypeAndMessage() throws {
        let failures = try Recording("failures")
        guard case let .failure(missing) = try failures.exit(of: "1") else { return XCTFail("expected a failure") }
        XCTAssertFalse(missing.isInterruption)
        XCTAssertEqual(missing.error?.type, "OrchestrationV2GetThreadProjectionError")
        XCTAssertEqual(missing.error?.value["threadId"], "thread:missing")
        XCTAssertFalse(try XCTUnwrap(missing.error?.message).isEmpty)

        guard case let .failure(unknownMethod) = try failures.exit(of: "3") else { return XCTFail("expected a failure") }
        XCTAssertNil(unknownMethod.error)
        XCTAssertEqual(unknownMethod.causes, [.die("Unknown request tag: orchestration.noSuchMethod")])
    }
}
