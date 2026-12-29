import XCTest
import AgentsProtocol
@testable import AgentsStore

final class ObservingTests: StoreTestCase {
    func testListsFollowTheServer() async throws {
        let store = try await self.openStore(with: Self.laptop)
        let servers = await Watcher(store.servers())
        let sessions = await Watcher(store.sessions())
        let requests = await Watcher(store.pendingRequests())
        let empty = try await [servers.next().count, sessions.next().count, requests.next().count]
        XCTAssertEqual(empty, [1, 0, 0])

        try await self.list([try shell("a")], in: store, from: "laptop")
        let listed = try await sessions.next().map(\.shell.title)
        XCTAssertEqual(listed, ["Explain the greeting"])

        let asking = try shell("a", #"{"pendingRuntimeRequest":{"id":"r","kind":"command","createdAt":"2026-12-30T10:00:00.000Z"}}"#)
        _ = try await store.apply([.threadUpdated(sequence: 201, .known(.active), asking)], from: "laptop")
        let asked = try await requests.next().map(\.request.id)
        XCTAssertEqual(asked, ["r"])

        try await store.removeServer("laptop")
        let end = try await [servers.next().count, requests.next().count]
        XCTAssertEqual(end, [0, 0])
    }

    func testDraftsAndReadingShowInTheList() async throws {
        let store = try await self.openStore(with: Self.laptop)
        let a = SessionId(server: "laptop", thread: "a")
        let unread = #"{"lastVisitedAt":"2026-12-30T10:00:00.000Z","latestRunCompletedAt":"2026-12-30T10:01:00.000Z"}"#
        try await self.list([try shell("a", unread)], in: store, from: "laptop")
        let sessions = await Watcher(store.sessions())
        _ = try await sessions.next()

        try await store.setDraft("Unsent", for: a)
        let draft = try await sessions.next().first?.draft
        XCTAssertEqual(draft, "Unsent")
        try await store.markRead(a)
        let isUnread = try await sessions.next().first?.isUnread
        XCTAssertEqual(isUnread, false)
    }

    func testASessionIsFollowedByAllWhoWatchIt() async throws {
        let store = try await self.openStore(with: Self.laptop)
        let items = try recorded(SubscribeThread.self, in: "streamed-reply")
        let one = try await Watcher(store.content(of: greeting))
        do {
            let other = try await Watcher(store.content(of: greeting))
            let nothing = try await [one.next(), other.next()]
            XCTAssertEqual(nothing, [nil, nil])
            _ = try await store.apply([items[0]], to: greeting)
            let both = try await [one.next(), other.next()].map { $0?.messages.count }
            XCTAssertEqual(both, [1, 1])
        }
        // The other one stopped watching, and what is saved meanwhile stays open for this one.
        try await store.save()
        _ = try await store.apply(Array(items.dropFirst()), to: greeting)
        let after = try await one.next()
        XCTAssertEqual(after?.messages.count, 2)

        try await store.removeServer("laptop")
        let removed = try await one.next()
        XCTAssertNil(removed)
    }
}
