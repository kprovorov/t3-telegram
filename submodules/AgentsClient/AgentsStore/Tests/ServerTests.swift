import XCTest
import AgentsProtocol
@testable import AgentsStore

final class ServerTests: StoreTestCase {
    func testServersAreListedByNameAndCanBeChanged() async throws {
        let store = try await self.openStore(with: Self.studio, Self.laptop)
        let servers = try await store.servers().current
        XCTAssertEqual(servers, [Self.laptop, Self.studio])

        try await self.list([try shell("a")], in: store, from: "laptop")
        var renamed = Self.laptop
        renamed.name = "Work"
        try await store.setServer(renamed)
        let changed = try await store.servers().current
        let sessions = try await store.sessions().current
        XCTAssertEqual(changed, [Self.studio, renamed])
        XCTAssertEqual(sessions.count, 1)
        let restarted = try await self.reopenStore().servers().current
        XCTAssertEqual(restarted, changed)
    }

    func testRemovingAServerRemovesAllOfItAndNothingElse() async throws {
        let store = try await self.openStore(with: Self.laptop, Self.studio)
        for server in ["laptop", "studio"] as [ServerId] {
            let session = SessionId(server: server, thread: greeting.thread)
            _ = try await store.apply(try recorded(SubscribeShell.self, in: "session-list"), from: server)
            _ = try await store.apply(try recorded(SubscribeThread.self, in: "approval"), to: session)
            try await store.setDraft("Draft for \(server)", for: session)
        }
        try await store.save()
        // Not saved yet when the server goes, and it must not come back with a later save.
        _ = try await store.apply([.synchronized(eventLogId: "later")], to: greeting)

        let removed = try await store.removeServer("laptop")
        XCTAssertEqual(removed.credentialReference, "key-1")
        try await store.save()

        for file in try self.files() {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains("key-1") || text.contains("Draft for laptop"), file.lastPathComponent)
        }
        let there = SessionId(server: "studio", thread: greeting.thread)
        for store in [store, try self.reopenStore()] {
            let servers = try await store.servers().current
            let sessions = try await store.sessions().current
            let content = try await store.content(of: there).current
            let draft = try await store.draft(for: there)
            XCTAssertEqual(servers, [Self.studio])
            XCTAssertEqual(sessions.map(\.id.server), ["studio", "studio"])
            XCTAssertNotNil(content)
            XCTAssertEqual(draft, "Draft for studio")
        }
        let filesLeft = try self.files().count

        // Paired again, it starts with nothing.
        try await store.setServer(Self.laptop)
        let cursor = try await store.cursor(of: "laptop")
        let sessionCursor = try await store.cursor(of: greeting)
        let content = try await store.content(of: greeting).current
        let draft = try await store.draft(for: greeting)
        XCTAssertNil(cursor)
        XCTAssertNil(sessionCursor)
        XCTAssertNil(content)
        XCTAssertNil(draft)
        XCTAssertEqual(try self.files().count, filesLeft + 1)
    }

    /// Its connection may deliver a little longer.
    func testWhatARemovedServerStillSendsIsRefused() async throws {
        let store = try await self.openStore(with: Self.laptop)
        try await store.removeServer("laptop")
        let calls: [() async throws -> Void] = [
            { _ = try await store.apply([.cursor(sequence: 1)], from: "laptop") },
            { _ = try await store.apply([ThreadStreamItem.synchronized(eventLogId: nil)], to: greeting) },
            { try await store.setDraft("Late", for: greeting) },
            { try await store.removeServer("laptop") },
        ]
        for (index, call) in calls.enumerated() {
            do {
                try await call()
                XCTFail("call \(index) was accepted")
            } catch AgentsStoreError.unknownServer {}
        }
        try await store.save()
        XCTAssertEqual(try self.files(), [])
    }

    func testARemovalThatWasCutShortIsFinishedAtTheNextStart() async throws {
        let store = try await self.openStore(with: Self.laptop)
        try await store.setDraft("Unsent", for: greeting)
        let folder = try XCTUnwrap(try self.files().first).deletingLastPathComponent()
        let removed = self.directory.appendingPathComponent("removed")
        try FileManager.default.createDirectory(at: removed, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: folder, to: removed.appendingPathComponent("1"))

        let servers = try await self.reopenStore().servers().current
        XCTAssertEqual(servers, [])
        XCTAssertEqual(try self.files(), [])
    }

    /// Ids come from servers. Nothing in them may lead out of the store's folder or to another id's file.
    func testAnyTextIsAnId() async throws {
        let ids = ["../../a", "/a", "a/b", "a", "A", "a_", "ä", "", ".", "..", "%2e"]
        let store = try self.reopenStore()
        let sessions = ids.flatMap { server in ids.map { SessionId(server: ServerId(server), thread: ThreadId($0)) } }
        for id in ids {
            let url = URL(string: "http://localhost:1")!
            try await store.setServer(Server(id: ServerId(id), name: id, address: url, credentialReference: id))
        }
        let items = try recorded(SubscribeThread.self, in: "approval")
        // Each has its own number of items, so that a mix-up would show.
        let taken = { (index: Int) in Array(items[..<(index % (items.count - 2) + 2)]) }
        for (index, session) in sessions.enumerated() { _ = try await store.apply(taken(index), to: session) }
        try await store.save()
        let restarted = try self.reopenStore()
        for (index, session) in sessions.enumerated() {
            let cursor = try await restarted.cursor(of: session)
            XCTAssertEqual(cursor?.sequence, lastSequence(of: taken(index)), "\(session)")
        }
        let names = try self.files().map { $0.path.lowercased() }
        XCTAssertEqual(names.count, sessions.count + ids.count)
        XCTAssertEqual(Set(names).count, names.count, "two ids share a file where capitals do not count")
    }
}
