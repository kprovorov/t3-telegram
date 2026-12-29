import XCTest
import AgentsProtocol

final class SessionListTests: XCTestCase {
    func testSubscribingMatchesTheRecordedRequest() throws {
        let recorded = try Recording("session-list").request(SubscribeShell.tag).payload
        XCTAssertEqual(try payload(of: SubscribeShell()), recorded)
    }

    func testResumingSendsTheCursorWithItsLog() throws {
        let payload = try payload(of: SubscribeShell(after: StreamCursor(sequence: 5, eventLogId: "log")))
        XCTAssertEqual(payload["afterSequence"], .integer(5))
        XCTAssertEqual(payload["eventLogId"], "log")
    }

    func testNothingInTheRecordingIsUnknown() throws {
        for case let .unknown(kind, _) in try Recording("session-list").items(of: SubscribeShell.self) {
            XCTFail("unknown item \(kind)")
        }
    }

    func testASnapshotListsSessionsAndProjects() throws {
        let items = try Recording("session-list").items(of: SubscribeShell.self, 1)
        guard case let .snapshot(snapshot) = items.first else { return XCTFail("expected a snapshot") }
        XCTAssertEqual(snapshot.projects.map(\.title), ["Sample project"])
        XCTAssertEqual(snapshot.threads.map(\.title), ["Explain the greeting", "Wait"])
        XCTAssertEqual(snapshot.threads.map(\.status), [.known(.completed), .known(.interrupted)])
        let thread = try XCTUnwrap(snapshot.threads.first)
        XCTAssertEqual(thread.projectId, snapshot.projects[0].id)
        XCTAssertEqual(thread.branch, "main")
        XCTAssertEqual(thread.modelSelection.instanceId, "scriptedAgent")
        XCTAssertEqual(thread.runtimeMode.known, .approvalRequired)
        XCTAssertNil(thread.pendingRuntimeRequest)
        XCTAssertNil(thread.archivedAt)
    }

    /// The server sends project details in a second snapshot, which holds no sessions. Taking it for a new list would
    /// empty the chat list.
    func testTheSecondSnapshotIsNotAList() throws {
        let items = try Recording("session-list").items(of: SubscribeShell.self, 1)
        XCTAssertEqual(items.count, 3)
        guard case let .repositoryIdentities(projects) = items[1] else { return XCTFail("expected identities") }
        XCTAssertEqual(projects.map(\.title), ["Sample project"])
        guard case .synchronized = items[2] else { return XCTFail("expected the end of the snapshot") }
    }

    /// Follows the list live, from the first item of the recording to the last, and compares it with the list the server
    /// sent afterwards.
    func testUpdatesAndPatchesAddUpToTheNextSnapshot() throws {
        let recording = try Recording("session-list")
        var threads: [ThreadId: ThreadShell] = [:]
        var sawApproval = false
        for item in try recording.items(of: SubscribeShell.self) {
            switch item {
            case let .threadUpdated(_, _, thread):
                threads[thread.id] = thread
            case let .threadPatched(_, _, id, patch):
                threads[id] = try patch.applied(to: XCTUnwrap(threads[id]))
                sawApproval = sawApproval || threads[id]?.pendingRuntimeRequest?.kind.known == .fileChange
            default:
                break
            }
        }
        XCTAssertTrue(sawApproval)
        guard case let .snapshot(snapshot) = try recording.items(of: SubscribeShell.self, 1).first else {
            return XCTFail("expected a snapshot")
        }
        XCTAssertEqual(threads, Dictionary(uniqueKeysWithValues: snapshot.threads.map { ($0.id, $0) }))
    }

    func testAPatchTellsNullFromAbsent() throws {
        guard case let .snapshot(snapshot) = try Recording("session-list").items(of: SubscribeShell.self, 1).first else {
            return XCTFail("expected a snapshot")
        }
        let thread = snapshot.threads[0]
        let untouched = try json("{}").decode(ThreadShellPatch.self).applied(to: thread)
        XCTAssertEqual(untouched, thread)
        let patched = try json(#"{"branch":null,"title":"New","newerField":1}"#).decode(ThreadShellPatch.self).applied(to: thread)
        XCTAssertNil(patched.branch)
        XCTAssertEqual(patched.title, "New")
        XCTAssertEqual(patched.updatedAt, thread.updatedAt)
    }

    func testAnUnknownItemStillMovesTheCursor() throws {
        let item = try SubscribeShell.item(from: json(#"{"kind":"thread.levitated","sequence":9}"#))
        guard case .unknown("thread.levitated", sequence: 9) = item else { return XCTFail("got \(item)") }
        XCTAssertEqual(item.sequence, 9)
        let unreadable = try SubscribeShell.item(from: json(#"{"kind":"thread.updated","sequence":10,"thread":{"new":"shape"}}"#))
        XCTAssertEqual(unreadable.sequence, 10)
        XCTAssertEqual(try SubscribeShell.item(from: json(#"{"sequence":11}"#)).sequence, 11)
        XCTAssertNil(try SubscribeShell.item(from: json(#"{"kind":"novelty","sequence":"12"}"#)).sequence)
        XCTAssertThrowsError(try SubscribeShell.item(from: json(#"{"kind":"snapshot","snapshot":{"snapshotSequence":13}}"#)))
    }

    /// The replay went over changes that are not for the list, so only `throughSequence` tells how far.
    func testAQuietReplaySaysHowFarItWent() throws {
        let recording = try Recording("quiet-replay")
        let asked = try recording.request(SubscribeShell.tag, 1).payload
        let items = try recording.items(of: SubscribeShell.self, 1)
        guard case let .synchronized(eventLogId: nil, throughSequence: sequence?) = items.last else { return XCTFail("got \(items)") }
        XCTAssertEqual(items.last?.sequence, sequence)
        let resumedAt = try XCTUnwrap(asked["afterSequence"]).decode(Int.self)
        XCTAssertGreaterThan(sequence, items.dropLast().compactMap(\.sequence).max() ?? resumedAt)

        // The next one starts there and has nothing to say.
        let next = try recording.request(SubscribeShell.tag, 2).payload
        XCTAssertEqual(next["afterSequence"], .integer(Int64(sequence)))
        guard case .synchronized(eventLogId: nil, throughSequence: nil) = try recording.items(of: SubscribeShell.self, 2).last else {
            return XCTFail("expected the end of the replay")
        }
    }

    /// The list says `thread.removed` of both sessions. The titles hold only the archived one.
    func testTheTitlesTellAnArchivedSessionFromADeletedOne() throws {
        let recording = try Recording("archive-and-delete")
        var removed: [ThreadId] = []
        for case let .threadRemoved(_, _, id) in try recording.items(of: SubscribeShell.self) where !removed.contains(id) { removed.append(id) }
        XCTAssertEqual(removed.count, 2)
        XCTAssertEqual(try payload(of: GetThreadTitles(threadIds: removed)), try recording.request(GetThreadTitles.tag).payload)
        XCTAssertEqual(try recording.response(to: GetThreadTitles.self).titles, [removed[0]: "Archive me"])
    }

    /// A session that is missing here counts as deleted, so an answer that is not understood must not pass for a short one.
    func testTitlesThatCannotBeReadAreAnError() throws {
        for answer in [#"{"a":"A","b":5}"#, #"{"a":"A","b":null}"#, "[]", "null"] {
            XCTAssertThrowsError(try json(answer).decode(ThreadTitles.self), answer)
        }
        XCTAssertEqual(try json("{}").decode(ThreadTitles.self).titles, [:])
    }

    func testAnUnreadableSessionDoesNotLoseTheList() throws {
        let recording = try Recording("session-list")
        let id = try recording.request(SubscribeShell.tag, 1).id
        var recorded: JSONValue?
        for case .chunk(id, let values) in try recording.serverMessages() where recorded == nil { recorded = values.first?["snapshot"] }
        let snapshot = try XCTUnwrap(recorded)
        XCTAssertEqual(try snapshot.decode(ShellSnapshot.self).threads.count, snapshot["threads"]?.array?.count)

        let odd = try json(#"{"new":"shape"}"#)
        let broken = try snapshot.appending(odd, to: "threads").appending(odd, to: "projects").appending(odd, to: "archivedThreads")
        XCTAssertEqual(try broken.decode(ShellSnapshot.self), try snapshot.decode(ShellSnapshot.self))
    }

    func testAnUnknownStatusDoesNotLoseTheSession() throws {
        let items = try Recording("session-list").items(of: SubscribeShell.self, 1)
        guard case let .snapshot(snapshot) = items.first else { return XCTFail("expected a snapshot") }
        let patch = try json(#"{"status":"levitating"}"#).decode(ThreadShellPatch.self)
        XCTAssertEqual(try patch.applied(to: snapshot.threads[0]).status, .unknown("levitating"))
    }
}

func payload<Request: RPCRequest>(of request: Request) throws -> JSONValue {
    try XCTUnwrap(json(ClientMessage.request(id: "1", request))["payload"])
}
