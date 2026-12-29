import XCTest
import AgentsProtocol
@testable import AgentsStore

final class SessionContentTests: StoreTestCase {
    /// `approval` starts with a snapshot of the very state that `streamed-reply` ends in.
    func testFollowingASessionLeadsToWhatTheServerHasInTheEnd() async throws {
        let store = try await self.openStore(with: Self.laptop)
        let streamed = try recorded(SubscribeThread.self, in: "streamed-reply")
        XCTAssertTrue(streamed.contains(where: \.isText))
        let applied = try await store.apply(streamed, to: greeting)
        XCTAssertEqual(applied, .upToDate)
        let followed = try await store.content(of: greeting).current

        _ = try await store.apply([try recorded(SubscribeThread.self, in: "approval")[0]], to: greeting)
        let loaded = try await store.content(of: greeting).current
        self.assertSame(try XCTUnwrap(followed), try XCTUnwrap(loaded))
    }

    func testAnInterruptedReplyKeepsItsText() async throws {
        let session = recordedSession("interrupt")
        let store = try await self.openStore(with: Self.laptop)
        _ = try await store.apply(try recorded(SubscribeThread.self, in: "interrupt"), to: session)
        let content = try await store.content(of: session).current

        let reply = try XCTUnwrap(content?.messages.last)
        XCTAssertEqual(reply.role, .known(.assistant))
        XCTAssertFalse(reply.text.isEmpty)
        XCTAssertFalse(reply.streaming)
        XCTAssertEqual(content?.runs.map(\.status), [.known(.interrupted)])
    }

    func testMissingTextAsksForANewSubscriptionAndKeepsWhatIsThere() async throws {
        let store = try await self.openStore(with: Self.laptop)
        let items = try recorded(SubscribeThread.self, in: "streamed-reply")
        let lost = try XCTUnwrap(items.firstIndex(where: \.isText))
        let applied = try await store.apply(Array(items[..<lost]), to: greeting)
        XCTAssertEqual(applied, .upToDate)
        let before = try await store.content(of: greeting).current

        let missed = try await store.apply(Array(items[(lost + 1)...]), to: greeting)
        XCTAssertEqual(missed, .needsNewSubscription)
        let cursor = try await store.cursor(of: greeting)
        let after = try await store.content(of: greeting).current
        XCTAssertNil(cursor)
        XCTAssertEqual(after?.messages, before?.messages)

        // Also after a restart, and until the server sends all of it again.
        try await store.save()
        let restarted = try self.reopenStore()
        let stillNone = try await restarted.cursor(of: greeting)
        XCTAssertNil(stillNone)
        let anew = try recorded(SubscribeThread.self, in: "approval")
        let recovered = try await restarted.apply(anew, to: greeting)
        let resumable = try await restarted.cursor(of: greeting)
        XCTAssertEqual(recovered, .upToDate)
        XCTAssertEqual(resumable, StreamCursor(sequence: lastSequence(of: anew), eventLogId: recordedLog))
    }

    /// The server may send an item twice where what it replays meets what is live.
    func testWhatWasAlreadyTakenInChangesNothing() async throws {
        let store = try await self.openStore(with: Self.laptop)
        let items = try recorded(SubscribeThread.self, in: "streamed-reply")
        _ = try await store.apply(items, to: greeting)
        let once = try await store.content(of: greeting).current
        // Pieces of text would not fit a second time.
        let applied = try await store.apply(items.filter(\.isText), to: greeting)
        let twice = try await store.content(of: greeting).current
        XCTAssertEqual(applied, .upToDate)
        XCTAssertEqual(once, twice)
    }

    func testTextOfSomethingUnreadableDoesNotStopTheSession() async throws {
        let store = try await self.openStore(with: Self.laptop)
        let items = try recorded(SubscribeThread.self, in: "approval")
        _ = try await store.apply(items, to: greeting)
        let next = lastSequence(of: items) + 1
        let delta = #"{"kind":"text-delta","sequence":\#(next),"target":"message","id":"nowhere","offset":5,"chunk":"x","occurredAt":"2026-12-29T00:00:00.000Z"}"#
        let applied = try await store.apply([try item(SubscribeThread.self, delta)], to: greeting)
        let cursor = try await store.cursor(of: greeting)
        XCTAssertEqual(applied, .upToDate)
        XCTAssertEqual(cursor?.sequence, next)
    }

    func testRowsAreInTheOrderOfTheConversation() async throws {
        let store = try await self.openStore(with: Self.laptop)
        try await self.start(rows: [row("inherited", 9, visibility: "inherited"), row("a", 1), row("c", 3)], in: store)
        try await self.send([row("b", 2), row("d", 4), row("a", 1, title: "changed"), row("c", 5)], in: store)

        let rows = try await store.content(of: greeting).current?.rows
        XCTAssertEqual(rows?.map(\.item.id), ["inherited", "a", "b", "d", "c"])
        XCTAssertEqual(rows?[1].item.title, "changed")
    }

    /// Sent while another run goes on, a message belongs to the conversation once its run starts.
    func testAQueuedMessageIsNoRowUntilItsRunStarts() async throws {
        let store = try await self.openStore(with: Self.laptop)
        try await self.start(rows: [row("a", 1, message: "turn_start")], in: store)
        func ids(whenRunIs status: String, _ sequence: Int, started: Bool = false) async throws -> [TurnItemId]? {
            _ = try await store.apply([try item(SubscribeThread.self, self.run(status, sequence, started: started))], to: greeting)
            return try await store.content(of: greeting).current?.rows.map(\.item.id)
        }
        _ = try await store.apply([try item(SubscribeThread.self, self.run("queued", 11))], to: greeting)
        try await self.send([row("queued", 2, message: "queued_turn")], in: store, from: 12)

        let queued = try await ids(whenRunIs: "queued", 13)
        let running = try await ids(whenRunIs: "running", 14, started: true)
        // As when the server restarts during the run.
        let stopped = try await ids(whenRunIs: "cancelled", 15, started: true)
        let cancelled = try await ids(whenRunIs: "cancelled", 16)
        XCTAssertEqual(queued, ["a"])
        XCTAssertEqual(running, ["a", "queued"])
        XCTAssertEqual(stopped, ["a", "queued"])
        XCTAssertEqual(cancelled, ["a"])
    }

    func testWhatWasRolledBackIsNoRow() async throws {
        let store = try await self.openStore(with: Self.laptop)
        try await self.start(rows: [row("other", 1, run: "r0"), row("a", 2)], in: store)
        _ = try await store.apply([try item(SubscribeThread.self, self.run("rolled_back", 11))], to: greeting)
        let rows = try await store.content(of: greeting).current?.rows
        XCTAssertEqual(rows?.map(\.item.id), ["other"])
    }

    /// The only mark of a deleted session that the server sends.
    func testADeletedSessionIsGoneWithItsDraft() async throws {
        try await self.checkRemoval { store, items in
            guard case let .snapshot(snapshot) = items[0] else { return XCTFail("no snapshot") }
            var thread = try JSONValue(encoding: snapshot.projection.thread).decode([String: JSONValue].self)
            thread["deletedAt"] = "2026-12-30T00:00:00.000Z"
            let gone = try JSONValue.object(thread).decode(AppThread.self)
            let last = lastSequence(of: items)
            let applied = try await store.apply([.event(sequence: last + 1, .threadUpdated(gone))], to: greeting)
            XCTAssertEqual(applied, .sessionDeleted)

            // The server ends the session's runs after that. They must not bring anything back.
            let late = try item(SubscribeThread.self, self.run("cancelled", last + 2))
            _ = try await store.apply([late], to: greeting)
        }
    }

    /// A server that deleted a session a while ago only refuses to open it.
    func testASessionCanBeRemovedByHand() async throws {
        try await self.checkRemoval { store, _ in try await store.removeSession(greeting) }
    }

    private func checkRemoval(_ remove: (AgentsStore, [ThreadStreamItem]) async throws -> Void) async throws {
        let store = try await self.openStore(with: Self.laptop)
        try await self.list([try shell("other")], in: store, from: "laptop")
        try await store.save()
        let files = try self.files().count

        let items = try recorded(SubscribeThread.self, in: "approval")
        try await self.list([try shell(greeting.thread), try shell("other")], in: store, from: "laptop")
        _ = try await store.apply(items, to: greeting)
        try await store.setDraft("Unsent", for: greeting)
        try await store.save()
        let watching = Watcher(try await store.content(of: greeting))
        _ = try await watching.next()

        try await remove(store, items)
        let seen = try await watching.next()
        XCTAssertNil(seen)
        try await store.save()
        // One more for the drafts, of which none is left.
        XCTAssertEqual(try self.files().count, files + 1)
        for store in [store, try self.reopenStore()] {
            let listed = try await store.sessions().current.map(\.id.thread)
            let content = try await store.content(of: greeting).current
            let draft = try await store.draft(for: greeting)
            let cursor = try await store.cursor(of: greeting)
            XCTAssertEqual(listed, ["other"])
            XCTAssertNil(content)
            XCTAssertNil(draft)
            XCTAssertNil(cursor)
        }
    }

    // MARK: Made-up sessions

    private func row(
        _ id: String, _ ordinal: Int, visibility: String = "local", run: String = "r1", title: String = "Row", message intent: String? = nil
    ) -> (visibility: String, item: String) {
        let content = intent.map {
            #""type":"user_message","messageId":"m-\#(id)","inputIntent":"\#($0)","text":"Hi","attachments":[],"createdBy":"user""#
        } ?? #""type":"reasoning","text":"Hm","streaming":false"#
        return (visibility, #"""
        {"id":"\#(id)","runId":"\#(run)","ordinal":\#(ordinal),"status":"completed","title":"\#(title)","startedAt":null,
         "completedAt":null,"updatedAt":"2026-12-29T00:00:00.000Z",\#(content)}
        """#)
    }

    private func run(_ status: String, _ sequence: Int, started: Bool = false) -> String {
        #"""
        {"kind":"event","sequence":\#(sequence),"event":{"type":"run.updated","payload":{"id":"r1","ordinal":1,"status":"\#(status)",
         "userMessageId":"m","modelSelection":{"instanceId":"i","model":"m"},"requestedAt":"2026-12-29T00:00:00.000Z",
         "startedAt":\#(started ? #""2026-12-29T00:00:01.000Z""# : "null")}}}
        """#
    }

    /// The recorded session at sequence 10, with other rows and no runs.
    private func start(rows: [(visibility: String, item: String)], in store: AgentsStore) async throws {
        guard case let .snapshot(recorded) = try recorded(SubscribeThread.self, in: "approval")[0] else { return XCTFail() }
        let thread = String(decoding: try JSONValue.data(encoding: recorded.projection.thread), as: UTF8.self)
        let visible = rows.enumerated().map { index, row in
            #"{"position":\#(index),"visibility":"\#(row.visibility)","sourceThreadId":"t","sourceItemId":"s","item":\#(row.item)}"#
        }.joined(separator: ",")
        let snapshot = #"""
        {"kind":"snapshot","snapshotSequence":10,"projection":{"thread":\#(thread),"runs":[],"messages":[],"plans":[],
         "runtimeRequests":[],"checkpoints":[],"visibleTurnItems":[\#(visible)],"updatedAt":"2026-12-29T00:00:00.000Z"}}
        """#
        let applied = try await store.apply([try item(SubscribeThread.self, snapshot)], to: greeting)
        XCTAssertEqual(applied, .upToDate)
        let count = try await store.content(of: greeting).current?.rows.count
        XCTAssertEqual(count, rows.count, "a row could not be read")
    }

    private func send(_ rows: [(visibility: String, item: String)], in store: AgentsStore, from sequence: Int = 11) async throws {
        for (index, row) in rows.enumerated() {
            let event = #"{"kind":"event","sequence":\#(sequence + index),"event":{"type":"turn-item.updated","payload":\#(row.item)}}"#
            let item = try item(SubscribeThread.self, event)
            guard case .event(_, .turnItemUpdated) = item else { return XCTFail("the row could not be read") }
            _ = try await store.apply([item], to: greeting)
        }
    }

    private func assertSame(_ followed: SessionContent, _ loaded: SessionContent, line: UInt = #line) {
        XCTAssertFalse(loaded.rows.isEmpty, line: line)
        // A snapshot has the time of the last event of any kind here. Without one it is that of the thread itself.
        let withoutTime = { (thread: AppThread) in
            try? JSONValue(encoding: thread).decode([String: JSONValue].self).filter { $0.key != "updatedAt" }
        }
        XCTAssertNotNil(withoutTime(loaded.thread), line: line)
        XCTAssertEqual(withoutTime(followed.thread), withoutTime(loaded.thread), line: line)
        XCTAssertEqual(followed.runs, loaded.runs, line: line)
        XCTAssertEqual(followed.messages, loaded.messages, line: line)
        XCTAssertEqual(followed.plans, loaded.plans, line: line)
        XCTAssertEqual(followed.runtimeRequests, loaded.runtimeRequests, line: line)
        XCTAssertEqual(followed.checkpoints, loaded.checkpoints, line: line)
        XCTAssertEqual(followed.rows.map(\.item.id), loaded.rows.map(\.item.id), line: line)
        for (one, other) in zip(followed.rows, loaded.rows) { XCTAssertEqual(one, other, line: line) }
    }
}
