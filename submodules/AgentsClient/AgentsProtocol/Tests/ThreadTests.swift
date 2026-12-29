import XCTest
import AgentsProtocol

final class ThreadTests: XCTestCase {
    private let recordings = ["streamed-reply", "approval", "interrupt"]

    private func events(_ name: String) throws -> [ThreadEvent] {
        try Recording(name).items(of: SubscribeThread.self).compactMap {
            if case let .event(_, event) = $0 { return event }
            return nil
        }
    }

    private func turnItems(_ name: String) throws -> [TurnItem] {
        try self.events(name).compactMap {
            if case let .turnItemUpdated(item) = $0 { return item }
            return nil
        }
    }

    // MARK: Requests

    func testLaunchingMatchesTheRecordedRequest() throws {
        let recorded = try Recording("streamed-reply").request(LaunchThread.tag).payload
        let launch = LaunchThread(
            commandId: CommandId(try XCTUnwrap(recorded["commandId"]?.string)),
            threadId: ThreadId(try XCTUnwrap(recorded["threadId"]?.string)),
            projectId: ProjectId(try XCTUnwrap(recorded["projectId"]?.string)),
            title: "Explain the greeting",
            modelSelection: ModelSelection(instanceId: "scriptedAgent", model: "default"),
            runtimeMode: .approvalRequired,
            workspaceStrategy: .root(),
            initialMessage: .init(
                messageId: MessageId(try XCTUnwrap(recorded["initialMessage"]?["messageId"]?.string)),
                text: "Read the greeting and explain it."
            )
        )
        XCTAssertEqual(try payload(of: launch), recorded)
    }

    func testWorkspaceStrategies() throws {
        func encoded(_ strategy: WorkspaceStrategy) throws -> JSONValue { try JSONValue(encoding: strategy) }
        XCTAssertEqual(try encoded(.root(branch: "dev")), try json(#"{"type":"root","branch":"dev"}"#))
        XCTAssertEqual(try encoded(.existingWorktree(path: "/w")), try json(#"{"type":"existing_worktree","worktreePath":"/w"}"#))
        XCTAssertEqual(
            try encoded(.worktree(baseRef: "main", branch: "feature", startFromOrigin: true)),
            try json(#"{"type":"worktree","baseRef":"main","branch":"feature","startFromOrigin":true}"#)
        )
    }

    func testSubscribingMatchesTheRecordedRequest() throws {
        let recorded = try Recording("streamed-reply").request(SubscribeThread.tag).payload
        let threadId = ThreadId(try XCTUnwrap(recorded["threadId"]?.string))
        XCTAssertEqual(try payload(of: SubscribeThread(threadId: threadId)), recorded)

        let resumed = try payload(of: SubscribeThread(threadId: threadId, after: StreamCursor(sequence: 5, eventLogId: "log")))
        XCTAssertEqual(resumed["afterSequence"], .integer(5))
        XCTAssertEqual(resumed["eventLogId"], "log")
    }

    func testSendingAMessageMatchesTheRecordedCommand() throws {
        let recording = try Recording("approval")
        let recorded = try recording.request(DispatchMessage.tag, 0).payload
        let message = DispatchMessage(
            commandId: CommandId(try XCTUnwrap(recorded["commandId"]?.string)),
            threadId: ThreadId(try XCTUnwrap(recorded["threadId"]?.string)),
            messageId: MessageId(try XCTUnwrap(recorded["messageId"]?.string)),
            text: "Change the greeting."
        )
        XCTAssertEqual(try payload(of: message), recorded)
        XCTAssertGreaterThan(try recording.response(to: DispatchMessage.self, 0).sequence, 0)
    }

    func testDeliveries() throws {
        func fields(_ delivery: DispatchMessage.Delivery) throws -> [String?] {
            let message = DispatchMessage(commandId: "c", threadId: "t", messageId: "m", text: "Hi", delivery: delivery)
            let payload = try payload(of: message)
            return [payload["dispatchMode"]?["type"]?.string, payload["deliveryIntent"]?.string]
        }
        XCTAssertEqual(try fields(.queue), ["queue_after_active", nil])
        XCTAssertEqual(try fields(.automatic), ["start_immediately", "auto"])
        XCTAssertEqual(try fields(.steer), ["start_immediately", "steer"])
        XCTAssertEqual(try fields(.restart), ["start_immediately", "restart"])
    }

    func testStoppingARunMatchesTheRecordedCommand() throws {
        let recorded = try Recording("interrupt").request(InterruptRun.tag).payload
        let interrupt = InterruptRun(
            commandId: CommandId(try XCTUnwrap(recorded["commandId"]?.string)),
            threadId: ThreadId(try XCTUnwrap(recorded["threadId"]?.string)),
            runId: RunId(try XCTUnwrap(recorded["runId"]?.string))
        )
        XCTAssertEqual(try payload(of: interrupt), recorded)
    }

    func testAnsweringMatchesTheRecordedCommand() throws {
        let recorded = try Recording("approval").request(RespondToRequest.tag, 1).payload
        let commandId = CommandId(try XCTUnwrap(recorded["commandId"]?.string))
        let threadId = ThreadId(try XCTUnwrap(recorded["threadId"]?.string))
        let requestId = RuntimeRequestId(try XCTUnwrap(recorded["requestId"]?.string))
        let approval = RespondToRequest(commandId: commandId, threadId: threadId, requestId: requestId, answer: .decision(.accept))
        XCTAssertEqual(try payload(of: approval), recorded)

        let answers = RespondToRequest(commandId: commandId, threadId: threadId, requestId: requestId, answer: .answers(["colour": "red"]))
        XCTAssertEqual(try payload(of: answers)["answers"], try json(#"{"colour":"red"}"#))
        XCTAssertNil(try payload(of: answers)["decision"])
    }

    // MARK: What the server sends

    /// The event types this module knows about and leaves alone. A new recording with any other type fails here.
    func testOnlyInternalEventsAreLeftUntyped() throws {
        let internals: Set<String> = [
            "node.updated", "run-attempt.created", "run-attempt.updated", "checkpoint-scope.created",
            "provider-session.attached", "provider-session.updated", "provider-thread.updated", "provider-turn.updated",
        ]
        for name in self.recordings {
            for item in try Recording(name).items(of: SubscribeThread.self) {
                switch item {
                case let .unknown(kind, _):
                    XCTFail("\(name): unknown item \(kind)")
                case let .event(_, event):
                    if case let .unknown(type, _) = event { XCTAssertTrue(internals.contains(type), "\(name): \(type)") }
                case let .snapshot(snapshot):
                    for row in snapshot.projection.visibleTurnItems { self.assertKnown(row.item, name) }
                default:
                    break
                }
            }
            try self.turnItems(name).forEach { self.assertKnown($0, name) }
        }
    }

    private func assertKnown(_ item: TurnItem, _ name: String) {
        if case let .unknown(type, _) = item.content { XCTFail("\(name): unknown turn item \(type)") }
        if case let .unknown(status) = item.status { XCTFail("\(name): unknown status \(status)") }
    }

    func testLaunchingAnswersWithTheNewSession() throws {
        let recording = try Recording("streamed-reply")
        let result = try recording.response(to: LaunchThread.self)
        XCTAssertEqual(result.threadId, result.projection.thread.id)
        XCTAssertEqual(result.projection.thread.title, "Explain the greeting")
        XCTAssertEqual(result.projection.messages.map(\.text), ["Read the greeting and explain it."])
        XCTAssertEqual(result.projection.messages.first?.role.known, .user)
        XCTAssertFalse(result.resumed)
    }

    func testAReplyStreamsInPieces() throws {
        var reply: Message?
        var pieces = 0
        for item in try Recording("streamed-reply").items(of: SubscribeThread.self) {
            switch item {
            case let .event(_, event):
                if case let .messageUpdated(message) = event, message.role.known == .assistant { reply = message }
            case let .textDelta(delta):
                var message = try XCTUnwrap(reply)
                XCTAssertEqual(delta.target, .message(message.id))
                message.text = try XCTUnwrap(delta.applied(to: message.text), "the text does not follow on")
                message.streaming = !delta.isLast
                reply = message
                pieces += 1
            default:
                break
            }
        }
        XCTAssertGreaterThan(pieces, 1)
        XCTAssertEqual(reply?.streaming, false)
        XCTAssertEqual(reply?.text, """
        The greeting says **Hello**.

        Non-ASCII text: naïve café 👋🏽 — fine.

        ```sh
        cat greeting.txt
        ```

        That is all.
        """)
    }

    func testAPieceThatDoesNotFollowOnIsRefused() throws {
        let item = try SubscribeThread.item(from: json("""
        {"kind":"text-delta","sequence":4,"target":"turn-item","id":"item:1","offset":3,"chunk":"!","occurredAt":"2026-12-29T20:30:58.519Z"}
        """))
        guard case let .textDelta(delta) = item else { return XCTFail("got \(item)") }
        XCTAssertEqual(delta.target, .turnItem("item:1"))
        XCTAssertFalse(delta.isLast)
        XCTAssertEqual(delta.applied(to: "👋a"), "👋a!")
        XCTAssertNil(delta.applied(to: "ab"))
        XCTAssertNil(delta.applied(to: "abcd"))
    }

    /// Where the server leaves a time out, it is the one before it.
    func testAPieceSaysWhenItsTextChanged() throws {
        let times = { (fields: String) -> [Date] in
            let item = try SubscribeThread.item(from: json("""
            {"kind":"text-delta","sequence":4,"target":"message","id":"m","offset":3,"chunk":"!",\(fields)}
            """))
            guard case let .textDelta(delta) = item else { return [] }
            return [delta.occurredAt, delta.updatedAt, delta.mirrorUpdatedAt]
        }
        let (one, two, three) = ("2026-12-29T20:30:03.000Z", "2026-12-29T20:30:02.000Z", "2026-12-29T20:30:01.000Z")
        let dates = try [one, two, three].map { try JSONValue.string($0).decode(Date.self) }
        XCTAssertEqual(try times(#""occurredAt":"\#(one)""#), [dates[0], dates[0], dates[0]])
        XCTAssertEqual(try times(#""occurredAt":"\#(one)","updatedAt":"\#(two)""#), [dates[0], dates[1], dates[1]])
        XCTAssertEqual(try times(#""occurredAt":"\#(one)","updatedAt":"\#(two)","mirrorUpdatedAt":"\#(three)""#), dates)
    }

    func testTheAgentsWorkIsShown() throws {
        let items = try self.turnItems("streamed-reply")
        let commands = items.compactMap { item -> TurnItem.CommandExecution? in
            if case let .commandExecution(command) = item.content { return command }
            return nil
        }
        XCTAssertEqual(commands.last?.input, "cat greeting.txt")
        XCTAssertEqual(commands.last?.exitCode, 0)
        XCTAssertEqual(commands.last?.outputOmitted, true)

        let plans = items.compactMap { item -> [PlanStep]? in
            if case let .todoList(_, steps) = item.content { return steps }
            return nil
        }
        XCTAssertEqual(plans.last?.map(\.text), ["Read the greeting", "Explain it"])
        XCTAssertEqual(plans.last?.map(\.status), [.known(.completed), .known(.running)])
    }

    func testAnApprovalIsAskedForAndAnswered() throws {
        let requests = try self.events("approval").compactMap { event -> RuntimeRequest? in
            if case let .runtimeRequestUpdated(request) = event { return request }
            return nil
        }
        XCTAssertEqual(requests.map(\.kind.known), [.fileChange, .fileChange])
        XCTAssertEqual(requests.map(\.status.known), [.pending, .resolved])
        XCTAssertEqual(requests.map(\.decision?.known), [nil, .accept])
        XCTAssertEqual(requests.first?.responseCapability.type.known, .live)

        let cards = try self.turnItems("approval").compactMap { item -> (Open<TurnItem.Status>, TurnItem.ApprovalRequest)? in
            if case let .approvalRequest(card) = item.content { return (item.status, card) }
            return nil
        }
        XCTAssertEqual(cards.map(\.0.known), [.waiting, .completed])
        XCTAssertEqual(cards.first?.1.requestId, requests.first?.id)
        XCTAssertEqual(cards.first?.1.prompt, "/sandbox/sample-project/greeting.txt")
    }

    func testAFinishedTurnListsItsFiles() throws {
        let checkpoints = try self.events("approval").compactMap { event -> Checkpoint? in
            if case let .checkpointCaptured(checkpoint) = event { return checkpoint }
            return nil
        }
        XCTAssertEqual(checkpoints.map(\.appRunOrdinal), [nil, 1, 2])
        XCTAssertEqual(checkpoints.last?.files, [.init(path: "greeting.txt", kind: "modified", additions: 2, deletions: 1)])
    }

    func testAnOpenedSessionHoldsItsHistory() throws {
        let items = try Recording("approval").items(of: SubscribeThread.self)
        guard case let .snapshot(snapshot) = items.first else { return XCTFail("expected a snapshot") }
        XCTAssertEqual(snapshot.projection.runs.map(\.ordinal), [1])
        XCTAssertEqual(snapshot.projection.messages.map(\.role.known), [.user, .assistant])
        guard case let .userMessage(sent) = snapshot.projection.visibleTurnItems.first?.item.content else {
            return XCTFail("expected the user's message")
        }
        XCTAssertEqual(sent.text, "Read the greeting and explain it.")
        guard case .synchronized = items[1] else { return XCTFail("expected the end of the snapshot") }
    }

    func testAStoppedRunIsInterrupted() throws {
        let statuses = try self.events("interrupt").compactMap { event -> Run.Status? in
            if case let .runUpdated(run) = event { return run.status.known }
            return nil
        }
        XCTAssertEqual(statuses.last, .interrupted)
    }

    // MARK: Newer servers

    func testAnUnknownEventStillMovesTheCursor() throws {
        let item = try SubscribeThread.item(from: json("""
        {"kind":"event","sequence":12,"event":{"type":"thread.levitated","payload":{"height":3}}}
        """))
        XCTAssertEqual(item.sequence, 12)
        guard case let .event(_, event) = item, case let .unknown("thread.levitated", payload) = event else {
            return XCTFail("got \(item)")
        }
        XCTAssertEqual(payload["height"], .integer(3))
        XCTAssertEqual(try SubscribeThread.item(from: json(#"{"kind":"novelty","sequence":13}"#)).sequence, 13)
        XCTAssertEqual(try SubscribeThread.item(from: json(#"{"kind":"event","sequence":14,"event":{"new":"shape"}}"#)).sequence, 14)
    }

    func testAnUnreadableStreamItemStillMovesTheCursor() throws {
        for (kind, fields) in [("text-delta", #""chunk":5"#), ("text-delta", #""target":"message""#), ("synchronized", #""eventLogId":5"#), ("event", #""event":5"#)] {
            let item = try SubscribeThread.item(from: json(#"{"kind":"\#(kind)","sequence":15,\#(fields)}"#))
            XCTAssertEqual(item.sequence, 15, kind)
        }
        XCTAssertEqual(try SubscribeThread.item(from: json(#"{"sequence":16}"#)).sequence, 16)
        XCTAssertNil(try SubscribeThread.item(from: json(#"{"kind":"novelty","sequence":"17"}"#)).sequence)
        XCTAssertThrowsError(try SubscribeThread.item(from: json(#"{"kind":"snapshot","snapshotSequence":18}"#)))
    }

    func testAnUnreadableRowDoesNotLoseTheSession() throws {
        let recorded = try XCTUnwrap(self.recordedSnapshot())
        let whole = try recorded.decode(ThreadSnapshot.self).projection
        let broken = try recorded.changing("projection") { projection in
            try ["runs", "messages", "plans", "runtimeRequests", "checkpoints", "visibleTurnItems"].reduce(projection) {
                try $0.appending(json(#"{"new":"shape"}"#), to: $1)
            }
        }.decode(ThreadSnapshot.self).projection
        XCTAssertEqual(broken.runs, whole.runs)
        XCTAssertEqual(broken.messages, whole.messages)
        XCTAssertEqual(broken.checkpoints, whole.checkpoints)
        XCTAssertEqual(broken.visibleTurnItems, whole.visibleTurnItems)
    }

    /// `Readable` skips what it cannot decode, so a mistake in a type would only show as missing rows.
    func testNoRecordedRowIsSkipped() throws {
        let recorded = try XCTUnwrap(self.recordedSnapshot())
        let projection = try recorded.decode(ThreadSnapshot.self).projection
        func count(_ key: String) -> Int? { recorded["projection"]?[key]?.array?.count }
        XCTAssertEqual(projection.runs.count, count("runs"))
        XCTAssertEqual(projection.messages.count, count("messages"))
        XCTAssertEqual(projection.plans.count, count("plans"))
        XCTAssertEqual(projection.checkpoints.count, count("checkpoints"))
        XCTAssertEqual(projection.visibleTurnItems.count, count("visibleTurnItems"))
        XCTAssertGreaterThan(projection.plans.count, 0)
    }

    private func recordedSnapshot() throws -> JSONValue? {
        for case let .chunk(_, values) in try Recording("approval").serverMessages() {
            if let snapshot = values.first(where: { $0["kind"] == "snapshot" }) { return snapshot }
        }
        return nil
    }

    /// One row the app cannot read, new or changed, must not cost the user the rest of the session.
    func testAnUnreadableTurnItemDoesNotLoseTheOthers() throws {
        let common = #""threadId":"t","runId":null,"ordinal":1,"status":"levitating","title":"Up","updatedAt":"2026-12-29T20:30:58.519Z""#
        let rows = try json("""
        [{"id":"1","type":"levitation","height":3,\(common)},
         {"id":"2","type":"command_execution","input":{"changed":"shape"},\(common)},
         {"id":"3","type":"reasoning","text":"Hm","streaming":false,"newerField":1,\(common)}]
        """).decode([TurnItem].self)
        XCTAssertEqual(rows.map(\.id), ["1", "2", "3"])
        XCTAssertEqual(rows.map(\.status), Array(repeating: .unknown("levitating"), count: 3))
        guard case let .unknown("levitation", raw) = rows[0].content else { return XCTFail("got \(rows[0])") }
        XCTAssertEqual(raw["height"], .integer(3))
        guard case .unknown("command_execution", _) = rows[1].content else { return XCTFail("got \(rows[1])") }
        guard case .reasoning = rows[2].content else { return XCTFail("got \(rows[2])") }
    }

    // MARK: Keeping a session

    func testWhatASessionHoldsReadsBackAsItWas() throws {
        func assertKept<T: Codable & Equatable>(_ value: T) throws {
            XCTAssertEqual(try JSONValue(parsing: JSONValue.data(encoding: value)).decode(T.self), value)
        }
        for name in self.recordings {
            for event in try self.events(name) {
                switch event {
                case let .threadUpdated(thread): try assertKept(thread)
                case let .runUpdated(run): try assertKept(run)
                case let .messageUpdated(message): try assertKept(message)
                case let .turnItemUpdated(item): try assertKept(item)
                case let .planUpdated(plan): try assertKept(plan)
                case let .runtimeRequestUpdated(request): try assertKept(request)
                case let .checkpointCaptured(checkpoint): try assertKept(checkpoint)
                case .unknown: break
                }
            }
        }
    }

    /// Most types do not occur in the recordings. The last one stands for those the app cannot read.
    func testEveryTypeOfTurnItemReadsBackAsItWas() throws {
        let contents = [
            #""type":"user_message","messageId":"m","text":"Hi","attachments":[],"inputIntent":"queued_turn""#,
            #""type":"assistant_message","messageId":"m","text":"Hi","streaming":true"#,
            #""type":"reasoning","text":"Hm","streaming":false"#,
            #""type":"proposed_plan","planId":"p","markdown":"Plan","streaming":true"#,
            #""type":"todo_list","planId":"p","steps":[{"id":"s","text":"Do","status":"pending"}]"#,
            #""type":"command_execution","input":"ls","output":"a","exitCode":1"#,
            #""type":"file_change","fileName":"a","operation":"edit","additions":1,"deletions":2,"diffStr":"+""#,
            #""type":"file_search","pattern":"a","results":[{"fileName":"a","line":1}]"#,
            #""type":"web_search","patterns":["a"],"results":[{"title":"A","url":"https://example.com"}]"#,
            #""type":"dynamic_tool","toolName":"t","input":{"a":[1,null]},"output":1.5"#,
            #""type":"subagent","childThreadId":"t","prompt":"Do","result":"Done""#,
            #""type":"approval_request","requestId":"r","requestKind":"command","prompt":"ls","options":[{"decision":"accept","label":"Yes"}]"#,
            #""type":"user_input_request","requestId":"r","questions":[{"id":"q","header":"H","question":"Q?","options":[{"label":"A","description":"a"}]}]"#,
            #""type":"checkpoint","checkpointId":"c","files":[{"path":"a","kind":"modified","additions":1,"deletions":0}]"#,
            #""type":"run_interrupt_request","message":"Stop""#,
            #""type":"run_interrupt_result","message":"Stopped""#,
            #""type":"notification","summary":"S","detail":"D""#,
            #""type":"system_notice","message":"M","level":"info""#,
            #""type":"error","failure":{"class":"usage_limit","message":"M","resetAt":"2026-12-29T20:30:58.519Z"}"#,
            #""type":"compaction","summary":"S""#,
            #""type":"levitation","height":3"#,
        ]
        for content in contents {
            let item = try json("""
            {"id":"i","runId":"r","ordinal":1,"status":"running","title":"T","startedAt":"2026-12-29T20:30:58.519Z",
             "completedAt":null,"updatedAt":"2026-12-29T20:30:59.001Z",\(content)}
            """).decode(TurnItem.self)
            if case let .unknown(type, _) = item.content { XCTAssertEqual(type, "levitation") }
            XCTAssertEqual(try JSONValue(encoding: item).decode(TurnItem.self), item)
        }
    }
}
