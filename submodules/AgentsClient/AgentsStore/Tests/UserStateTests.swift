import XCTest
import AgentsProtocol
@testable import AgentsStore

/// Drafts and what the user has read.
final class UserStateTests: StoreTestCase {
    func testADraftIsKeptAtOnceAndPerSession() async throws {
        let store = try await self.openStore(with: Self.laptop, Self.studio)
        let there = SessionId(server: "studio", thread: greeting.thread)
        try await self.list([try shell(greeting.thread)], in: store, from: "laptop")
        try await store.setDraft("Here", for: greeting)
        try await store.setDraft("There", for: there)
        let listed = try await store.sessions().current.map(\.draft)
        XCTAssertEqual(listed, ["Here"])

        // Nobody called `save`.
        let restarted = try self.reopenStore()
        let here = try await restarted.draft(for: greeting)
        let other = try await restarted.draft(for: there)
        XCTAssertEqual(here, "Here")
        XCTAssertEqual(other, "There")

        try await restarted.setDraft("", for: greeting)
        try await restarted.setDraft(nil, for: there)
        for store in [restarted, try self.reopenStore()] {
            let here = try await store.draft(for: greeting)
            let other = try await store.draft(for: there)
            XCTAssertNil(here)
            XCTAssertNil(other)
        }
    }

    func testASessionIsUnreadOnceARunFinishedAfterTheLastVisit() async throws {
        let cases: [(row: String, isUnread: Bool)] = [
            (#"{"lastVisitedAt":"2026-12-30T10:00:00.000Z","latestRunCompletedAt":"2026-12-30T10:00:01.000Z"}"#, true),
            (#"{"lastVisitedAt":"2026-12-30T10:00:01.000Z","latestRunCompletedAt":"2026-12-30T10:00:01.000Z"}"#, false),
            (#"{"lastVisitedAt":null,"latestRunCompletedAt":"2026-12-30T10:00:01.000Z"}"#, false),
            (#"{"lastVisitedAt":"2026-12-30T10:00:00.000Z","latestRunCompletedAt":null}"#, false),
            // The user stopped it, so they know.
            (#"{"lastVisitedAt":"2026-12-30T10:00:00.000Z","latestRunCompletedAt":"2026-12-30T10:00:01.000Z","status":"interrupted"}"#, false),
        ]
        let store = try await self.openStore(with: Self.laptop)
        for (row, isUnread) in cases {
            try await self.list([try shell("a", row)], in: store, from: "laptop")
            let session = try await store.sessions().current.first
            XCTAssertEqual(session?.isUnread, isUnread, row)
        }
    }

    func testReadingASessionLastsUntilTheNextRunFinishes() async throws {
        let store = try await self.openStore(with: Self.laptop)
        let a = SessionId(server: "laptop", thread: "a")
        func isUnread(_ store: AgentsStore, finishedAt minute: Int) async throws -> Bool? {
            let row = #"{"lastVisitedAt":"2026-12-30T10:00:00.000Z","latestRunCompletedAt":"2026-12-30T10:0\#(minute):00.000Z"}"#
            try await self.list([try shell("a", row)], in: store, from: "laptop")
            return try await store.sessions().current.first?.isUnread
        }
        let before = try await isUnread(store, finishedAt: 1)
        try await store.markRead(a)
        let after = try await store.sessions().current.first?.isUnread
        XCTAssertEqual(before, true)
        XCTAssertEqual(after, false)

        let restarted = try self.reopenStore()
        let stillRead = try await isUnread(restarted, finishedAt: 1)
        let next = try await isUnread(restarted, finishedAt: 2)
        XCTAssertEqual(stillRead, false)
        XCTAssertEqual(next, true)
    }

    /// The open session hears of the end of a run before the list does. The user saw it, so the list must not call it news.
    func testReadingCoversWhatTheListDoesNotKnowYet() async throws {
        let store = try await self.openStore(with: Self.laptop)
        let list = try recorded(SubscribeShell.self, in: "session-list")
        let last = try XCTUnwrap(list.lastIndex {
            guard case let .threadUpdated(_, _, shell) = $0 else { return false }
            return shell.id == greeting.thread && shell.status == .known(.completed)
        })
        _ = try await store.apply(Array(list[..<last]), from: "laptop")
        _ = try await store.apply(try recorded(SubscribeThread.self, in: "approval"), to: greeting)
        let watching = try await store.content(of: greeting)
        try await store.markRead(greeting)
        _ = try await store.apply([list[last]], from: "laptop")

        let session = try await store.sessions().current.first { $0.id == greeting }
        XCTAssertEqual(session?.shell.status, .known(.completed))
        XCTAssertEqual(session?.isUnread, false)
        withExtendedLifetime(watching) {}
    }
}
