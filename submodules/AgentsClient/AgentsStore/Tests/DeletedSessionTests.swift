import XCTest
import AgentsProtocol
@testable import AgentsStore

/// Sessions that left the list. The server does not say whether they were archived or deleted, so the store asks to be told
/// which of them still exist, and deletes only what is certainly gone.
final class DeletedSessionTests: StoreTestCase {
    private let a = SessionId(server: "laptop", thread: "a")
    private let b = SessionId(server: "laptop", thread: "b")

    /// Real traffic: one session is archived in another app and one is deleted.
    func testADeletedSessionGoesAndAnArchivedOneStays() async throws {
        let store = try await self.openStore(with: Self.laptop)
        let items = try recorded(SubscribeShell.self, in: "archive-and-delete")
        var removed: [ThreadId] = []
        for case let .threadRemoved(_, _, id) in items where !removed.contains(id) { removed.append(id) }
        let (archived, deleted) = (SessionId(server: "laptop", thread: removed[0]), SessionId(server: "laptop", thread: removed[1]))
        for session in [archived, deleted] {
            _ = try await store.apply(try recorded(SubscribeThread.self, in: "approval"), to: session)
            try await store.markRead(session)
        }
        let watching = Watcher(try await store.content(of: deleted))
        _ = try await watching.next()

        let check = try question(in: try await store.apply(items, from: "laptop"))
        XCTAssertEqual(Set(check.threads), Set(removed))
        // Until there is an answer, both are kept.
        try await self.assertContent(of: [archived, deleted], isStored: true, in: store)

        try await store.apply(try recordedAnswer(to: GetThreadTitles.self, in: "archive-and-delete"), to: check)
        let seen = try await watching.next()
        XCTAssertNil(seen)
        try await store.save()
        for store in [store, try self.reopenStore()] {
            try await self.assertContent(of: [archived], isStored: true, in: store)
            try await self.assertContent(of: [deleted], isStored: false, in: store)
            let listed = try await store.sessions().current.map(\.id)
            XCTAssertFalse(listed.contains(archived) || listed.contains(deleted))
        }
    }

    /// An error and a server that cannot be reached give no answer, and without one nothing changes. The store asks again as
    /// soon as the list has caught up the next time, also after a restart of the app.
    func testWithoutAnAnswerNothingIsDeleted() async throws {
        let store = try await self.openListOfTwo()
        let check = try question(in: try await store.apply([.threadRemoved(sequence: 201, .known(.active), "a")], from: "laptop"))
        XCTAssertEqual(check.threads, ["a"])
        try await store.save()

        let restarted = try self.reopenStore()
        try await self.assertContent(of: [self.a, self.b], isStored: true, in: restarted)
        let again = try question(in: try await restarted.apply([.synchronized(eventLogId: nil, throughSequence: nil)], from: "laptop"))
        XCTAssertEqual(again.threads, check.threads)
        try await restarted.apply(try titles(["b"]), to: again)
        try await self.assertContent(of: [self.a], isStored: false, in: restarted)
    }

    /// The server's list may lack a session that exists, and this app may not be able to read one of its rows.
    func testASessionMissingFromAPartialListIsKept() async throws {
        let unreadable = try JSONValue.object([
            "kind": "snapshot", "snapshot": .object([
                "snapshotSequence": .integer(210), "eventLogId": .string(recordedLog), "projects": .array([]), "archivedThreads": .array([]),
                "threads": .array([.object(["id": "a", "title": .integer(5)]), try JSONValue(encoding: try shell("b"))]),
            ]),
        ]).decode(ShellStreamItem.self)
        for partial in [unreadable, ShellStreamItem.snapshot(try snapshot(of: [try shell("b")], at: 210))] {
            let store = try await self.openListOfTwo()
            let applied = try await store.apply([partial, .synchronized(eventLogId: nil, throughSequence: nil)], from: "laptop")
            let check = try question(in: applied)
            XCTAssertEqual(check.threads, ["a"])
            try await store.apply(try titles(["a"]), to: check)
            try await self.assertContent(of: [self.a, self.b], isStored: true, in: store)

            // The answer settles it: the next time, there is nothing to ask.
            let next = try await store.apply([.synchronized(eventLogId: nil, throughSequence: nil)], from: "laptop")
            XCTAssertEqual(next, .upToDate)
            try await store.removeServer("laptop")
        }
    }

    /// A server that was restored from a backup, or lost its database, does not know what was newer. That is not deleted.
    func testWhatAnotherEventLogDoesNotKnowIsKept() async throws {
        let store = try await self.openListOfTwo()
        // One of them was archived before, and the server had said so.
        let before = try question(in: try await store.apply([.threadRemoved(sequence: 201, .known(.active), "b")], from: "laptop"))
        try await store.apply(try titles(["b"]), to: before)

        let applied = try await store.apply([
            .snapshot(try snapshot(of: [], at: 3, eventLogId: "restored")), .synchronized(eventLogId: nil, throughSequence: nil),
        ], from: "laptop")
        let check = try question(in: applied)
        XCTAssertEqual(check.threads, ["a", "b"])
        try await store.apply(try titles(["b"]), to: check)
        try await self.assertContent(of: [self.a, self.b], isStored: true, in: store)

        // From here on this log knows b, so that its deletion can be told.
        _ = try await store.apply([.threadRemoved(sequence: 4, .known(.active), "b")], from: "laptop")
        let next = try question(in: try await store.apply([.synchronized(eventLogId: nil, throughSequence: nil)], from: "laptop"))
        try await store.apply(try titles([]), to: next)
        try await self.assertContent(of: [self.a], isStored: true, in: store)
        try await self.assertContent(of: [self.b], isStored: false, in: store)
    }

    /// A session may be back before the answer comes, or the server says in between that it counts anew.
    func testAnAnswerThatCameTooLateDeletesNothing() async throws {
        let events: [[ShellStreamItem]] = [
            [.snapshot(try snapshot(of: [try shell("b")], at: 3, eventLogId: "restored"))],
            [.threadUpdated(sequence: 202, .known(.active), try shell("a"))],
        ]
        for items in events {
            let store = try await self.openListOfTwo()
            let check = try question(in: try await store.apply([.threadRemoved(sequence: 201, .known(.active), "a")], from: "laptop"))
            _ = try await store.apply(items, from: "laptop")
            try await store.apply(try titles([]), to: check)
            try await self.assertContent(of: [self.a, self.b], isStored: true, in: store)
            try await store.removeServer("laptop")
        }

        // The phone lost the connection. What answers now may be a server restored from a backup that does not have the session,
        // and its list has not said so yet.
        let store = try await self.openListOfTwo()
        let check = try question(in: try await store.apply([.threadRemoved(sequence: 201, .known(.active), "a")], from: "laptop"))
        _ = try await store.cursor(of: "laptop")
        try await store.apply(try titles([]), to: check)
        try await self.assertContent(of: [self.a], isStored: true, in: store)

        try await store.removeServer("laptop")
        do {
            try await store.apply(try titles([]), to: check)
            XCTFail("nothing was thrown")
        } catch AgentsStoreError.unknownServer {}
    }

    /// The first question is still open when the session is deleted. Its answer, given before that, comes in after the list
    /// told of the deletion.
    func testAnArchivedSessionThatIsDeletedNextGoes() async throws {
        let store = try await self.openListOfTwo()
        let first = try question(in: try await store.apply([.threadRemoved(sequence: 201, .known(.active), "a")], from: "laptop"))
        let second = try question(in: try await store.apply([.threadRemoved(sequence: 202, .known(.active), "a")], from: "laptop"))
        try await store.apply(try titles(["a"]), to: first)
        try await self.assertContent(of: [self.a], isStored: true, in: store)
        try await store.apply(try titles([]), to: second)
        try await self.assertContent(of: [self.a], isStored: false, in: store)
    }

    // MARK: Drafts

    /// What the user wrote exists nowhere else. The session's row stays with it until they throw it away.
    func testADeletedSessionStaysInTheListForItsDraft() async throws {
        let inItsOwnStream = { (store: AgentsStore) in
            let applied = try await store.apply([try deletion(in: try recorded(SubscribeThread.self, in: "approval"))], to: self.a)
            XCTAssertEqual(applied, .sessionDeleted)
        }
        let whenAsked = { (store: AgentsStore) in
            let check = try question(in: try await store.apply([.threadRemoved(sequence: 201, .known(.active), "a")], from: "laptop"))
            try await store.apply(try titles([]), to: check)
        }
        for delete in [inItsOwnStream, whenAsked] {
            for discard in [{ try await $0.setDraft(nil, for: $1) }, { try await $0.removeSession($1) }] as [(AgentsStore, SessionId) async throws -> Void] {
                let store = try await self.openListOfTwo()
                try await store.setDraft("Unsent", for: self.a)
                try await delete(store)
                try await self.assertContent(of: [self.a], isStored: false, in: store)

                // Neither the list nor the server's word that it left changes that.
                let after: [ShellStreamItem] = [
                    .threadRemoved(sequence: 203, .known(.active), "a"), .snapshot(try snapshot(of: [try shell("b")], at: 210)),
                    .synchronized(eventLogId: nil, throughSequence: nil),
                ]
                let applied = try await store.apply(after, from: "laptop")
                XCTAssertEqual(applied, .upToDate)
                try await store.save()
                let restarted = try self.reopenStore()
                for store in [store, restarted] {
                    let row = try await store.sessions().current.first { $0.id == self.a }
                    XCTAssertEqual(row?.draft, "Unsent")
                    XCTAssertEqual(row?.isGoneFromServer, true)
                    XCTAssertEqual(row?.isUnread, false)
                    let other = try await store.sessions().current.first { $0.id == self.b }
                    XCTAssertEqual(other?.isGoneFromServer, false)
                }

                try await discard(restarted, self.a)
                try await restarted.save()
                for store in [restarted, try self.reopenStore()] {
                    let listed = try await store.sessions().current.map(\.id)
                    let draft = try await store.draft(for: self.a)
                    XCTAssertEqual(listed, [self.b])
                    XCTAssertNil(draft)
                }
                try await restarted.removeServer("laptop")
            }
        }
    }

    /// A restored server does not know the session. That is no reason to delete it, nor to hide the draft in it.
    func testADraftShowsAlsoIfTheServerNeverHeardOfItsSession() async throws {
        let store = try await self.openListOfTwo()
        try await store.setDraft("Unsent", for: self.a)
        let restored: [ShellStreamItem] = [
            .snapshot(try snapshot(of: [try shell("b")], at: 3, eventLogId: "restored")), .synchronized(eventLogId: nil, throughSequence: nil),
        ]
        try await store.apply(try titles([]), to: try question(in: try await store.apply(restored, from: "laptop")))
        try await self.assertContent(of: [self.a], isStored: true, in: store)
        let row = try await store.sessions().current.first { $0.id == self.a }
        XCTAssertEqual(row?.draft, "Unsent")
        XCTAssertEqual(row?.isGoneFromServer, true)

        // Once the server has it again, it is a session like others.
        let next = try await store.apply([.synchronized(eventLogId: nil, throughSequence: nil)], from: "laptop")
        try await store.apply(try titles(["a"]), to: try question(in: next))
        let listed = try await store.sessions().current.map(\.id)
        XCTAssertEqual(listed, [self.b])

        try await store.setDraft(nil, for: self.a)
        try await self.assertContent(of: [self.a], isStored: true, in: store)
    }

    /// A question that a deleted session had open is nothing the user could still answer.
    func testADeletedSessionWaitsForNothing() async throws {
        let store = try await self.openStore(with: Self.laptop)
        let request = #"{"pendingRuntimeRequest":{"id":"r","kind":"command","createdAt":"2026-12-29T00:00:00.000Z"}}"#
        try await self.list([try shell("a", request)], in: store, from: "laptop")
        let before = try await store.pendingRequests().current.count
        XCTAssertEqual(before, 1)
        try await store.setDraft("Unsent", for: self.a)
        let check = try question(in: try await store.apply([.threadRemoved(sequence: 201, .known(.active), "a")], from: "laptop"))
        try await store.apply(try titles([]), to: check)
        let rows = try await store.sessions().current.count
        let after = try await store.pendingRequests().current
        XCTAssertEqual(rows, 1)
        XCTAssertEqual(after, [])
    }

    // MARK: Helpers

    /// Sessions a and b, listed at sequence 200 and saved with their content.
    private func openListOfTwo() async throws -> AgentsStore {
        let store = try await self.openStore(with: Self.laptop)
        try await self.list([try shell("a"), try shell("b")], in: store, from: "laptop")
        for session in [self.a, self.b] {
            _ = try await store.apply(try recorded(SubscribeThread.self, in: "approval"), to: session)
        }
        try await store.save()
        return store
    }

    private func assertContent(of sessions: [SessionId], isStored: Bool, in store: AgentsStore, line: UInt = #line) async throws {
        for session in sessions {
            let content = try await store.content(of: session).current
            XCTAssertEqual(content != nil, isStored, session.thread.description, line: line)
        }
    }
}

private func question(in applied: Applied, line: UInt = #line) throws -> ExistenceCheck {
    guard case let .needsExistenceCheck(check) = applied else {
        XCTFail("got \(applied)", line: line)
        throw CancellationError()
    }
    return check
}

/// The answer of a server on which these sessions exist.
private func titles(_ existing: [String]) throws -> ThreadTitles {
    try JSONValue.object(Dictionary(uniqueKeysWithValues: existing.map { ($0, "Title") })).decode(ThreadTitles.self)
}
