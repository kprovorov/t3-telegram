import XCTest
import AgentsProtocol
@testable import AgentsStore

final class SessionListTests: StoreTestCase {
    func testASnapshotListsItsSessionsByLastActivity() async throws {
        let store = try await self.openStore(with: Self.laptop)
        let applied = try await store.apply(try recorded(SubscribeShell.self, in: "session-list", 1), from: "laptop")
        XCTAssertEqual(applied, .upToDate)

        let sessions = try await store.sessions().current
        XCTAssertEqual(sessions.map(\.shell.title), ["Wait", "Explain the greeting"])
        XCTAssertEqual(sessions.map(\.id.server), ["laptop", "laptop"])
        XCTAssertEqual(sessions.map(\.project?.title), ["Sample project", "Sample project"])
    }

    /// The recording follows the list live, then loads it anew. Both ways must lead to the same list.
    func testFollowingTheListLeadsToWhatTheServerListsInTheEnd() async throws {
        let followed = try await self.openStore(with: Self.laptop, Self.studio)
        _ = try await followed.apply(try recorded(SubscribeShell.self, in: "session-list", 0), from: "laptop")
        _ = try await followed.apply(try recorded(SubscribeShell.self, in: "session-list", 1), from: "studio")

        let sessions = try await followed.sessions().current
        let live = sessions.filter { $0.id.server == "laptop" }
        let loaded = sessions.filter { $0.id.server == "studio" }
        XCTAssertEqual(live.count, 2)
        XCTAssertEqual(live.map(\.shell), loaded.map(\.shell))
        XCTAssertEqual(live.map(\.project), loaded.map(\.project))
    }

    func testSessionsOfAllServersAreInOneList() async throws {
        let store = try await self.openStore(with: Self.laptop, Self.studio)
        try await self.list([try shell("a", #"{"latestRunCompletedAt":"2026-12-30T10:00:00.000Z"}"#),
                             try shell("b", #"{"latestRunCompletedAt":"2026-12-30T12:00:00.000Z"}"#)], in: store, from: "laptop")
        // The same id on two servers is two sessions.
        try await self.list([try shell("a", #"{"latestRunCompletedAt":"2026-12-30T11:00:00.000Z"}"#)], in: store, from: "studio")

        let ids = try await store.sessions().current.map(\.id)
        XCTAssertEqual(ids, [SessionId(server: "laptop", thread: "b"), SessionId(server: "studio", thread: "a"),
                             SessionId(server: "laptop", thread: "a")])
    }

    func testSubagentsAreInNoListButTheirRequestsAre() async throws {
        let store = try await self.openStore(with: Self.laptop)
        let lineage = #""lineage":{"parentThreadId":"a","relationshipToParent":"subagent","rootThreadId":"a"}"#
        let request = { (id: String, minute: Int) in
            #""pendingRuntimeRequest":{"id":"\#(id)","kind":"command","createdAt":"2026-12-30T10:0\#(minute):00.000Z"}"#
        }
        try await self.list([try shell("a", "{\(request("second", 2))}"), try shell("child", "{\(lineage),\(request("first", 1))}")],
                            in: store, from: "laptop")

        let sessions = try await store.sessions().current.map(\.id.thread)
        let requests = try await store.pendingRequests().current
        XCTAssertEqual(sessions, ["a"])
        XCTAssertEqual(requests.map(\.request.id), ["first", "second"])
        XCTAssertEqual(requests.map(\.session.thread), ["child", "a"])
    }

    func testAPendingRequestGoesOnceItIsAnswered() async throws {
        let store = try await self.openStore(with: Self.laptop)
        let items = try recorded(SubscribeShell.self, in: "session-list", 0)
        var pending: [PendingRequest] = []
        var taken = 0
        while pending.isEmpty, taken < items.count {
            _ = try await store.apply([items[taken]], from: "laptop")
            pending = try await store.pendingRequests().current
            taken += 1
        }
        XCTAssertEqual(pending.map(\.session), [greeting])
        XCTAssertEqual(pending.map(\.title), ["Explain the greeting"])

        _ = try await store.apply(Array(items[taken...]), from: "laptop")
        let left = try await store.pendingRequests().current
        XCTAssertEqual(left, [])
    }

    /// The server sends a session list without some of its sessions when it wants to be quick, and calls a session removed
    /// when it was only archived.
    func testASessionThatIsNoLongerListedKeepsWhatTheUserHasOfIt() async throws {
        let store = try await self.openStore(with: Self.laptop)
        _ = try await store.apply(try recorded(SubscribeThread.self, in: "approval"), to: greeting)
        let row = try shell(greeting.thread)
        let other = try shell("other")

        let waysToGo: [[ShellStreamItem]] = [
            [.snapshot(try snapshot(of: [other], at: 200))],
            [.threadRemoved(sequence: 201, .known(.active), greeting.thread)],
            [.threadUpdated(sequence: 201, .known(.archive), row)],
        ]
        for items in waysToGo {
            _ = try await store.apply([.snapshot(try snapshot(of: [row, other], at: 200))], from: "laptop")
            try await store.setDraft("Unsent", for: greeting)
            _ = try await store.apply(items, from: "laptop")

            let listed = try await store.sessions().current.map(\.id.thread)
            let draft = try await store.draft(for: greeting)
            let content = try await store.content(of: greeting).current
            XCTAssertEqual(listed, ["other"])
            XCTAssertEqual(draft, "Unsent")
            XCTAssertEqual(content?.thread.title, "Explain the greeting")

            _ = try await store.apply([.threadUpdated(sequence: 202, .known(.active), row)], from: "laptop")
            let back = try await store.sessions().current.first { $0.id == greeting }
            XCTAssertEqual(back?.draft, "Unsent")
        }
    }

    /// The server may send only what changed when a session comes back from the archive.
    func testAnArchivedSessionComesBackWithAPatch() async throws {
        let store = try await self.openStore(with: Self.laptop)
        let archive = ShellStreamItem.snapshot(try snapshot(of: [try shell("b")], archived: [try shell("a")], at: 200))
        _ = try await store.apply([archive, .threadUpdated(sequence: 201, .known(.archive), try shell("b"))], from: "laptop")
        let none = try await store.sessions().current
        XCTAssertEqual(none, [])

        let patch = try JSONValue(parsing: Data(#"{"archivedAt":null}"#.utf8)).decode(ThreadShellPatch.self)
        _ = try await store.apply([.threadPatched(sequence: 202, .known(.active), "a", patch),
                                   .threadPatched(sequence: 203, .known(.active), "b", patch)], from: "laptop")
        let back = try await store.sessions().current.map(\.id.thread)
        XCTAssertEqual(back, ["a", "b"])
    }

    func testAPatchForAnUnknownSessionIsSkipped() async throws {
        let store = try await self.openStore(with: Self.laptop)
        try await self.list([try shell("a")], in: store, from: "laptop")
        let patch = try JSONValue(parsing: Data(#"{"title":"New"}"#.utf8)).decode(ThreadShellPatch.self)
        let applied = try await store.apply([.threadPatched(sequence: 201, .known(.active), "nowhere", patch),
                                             .threadPatched(sequence: 202, .known(.active), "a", patch)], from: "laptop")
        let titles = try await store.sessions().current.map(\.shell.title)
        XCTAssertEqual(applied, .upToDate)
        XCTAssertEqual(titles, ["New"])
    }

    /// The server resolves the repository of a project later than it sends the project, and may send it again without.
    func testAProjectKeepsItsRepositoryWhileItsFolderStays() async throws {
        let store = try await self.openStore(with: Self.laptop)
        let project = { (folder: String, repository: String) in
            try JSONValue(parsing: Data(#"""
            {"id":"p","title":"P","workspaceRoot":"\#(folder)","repositoryIdentity":\#(repository),"defaultModelSelection":null,
             "createdAt":"2026-12-29T00:00:00.000Z","updatedAt":"2026-12-29T00:00:00.000Z"}
            """#.utf8)).decode(Project.self)
        }
        func repository() async throws -> JSONValue? { try await store.sessions().current.first?.project?.repositoryIdentity }

        try await self.list([try shell("a", #"{"projectId":"p"}"#)], in: store, from: "laptop")
        _ = try await store.apply([.projectUpdated(sequence: 201, try project("/one", "null")),
                                   .repositoryIdentities([try project("/one", #"{"name":"repo"}"#)])], from: "laptop")
        let resolved = try await repository()
        XCTAssertEqual(resolved?["name"], "repo")

        _ = try await store.apply([.projectUpdated(sequence: 202, try project("/one", "null"))], from: "laptop")
        let kept = try await repository()
        XCTAssertEqual(kept?["name"], "repo")

        _ = try await store.apply([.projectUpdated(sequence: 203, try project("/two", "null"))], from: "laptop")
        let moved = try await repository()
        XCTAssertNil(moved?["name"])

        _ = try await store.apply([.projectRemoved(sequence: 204, "p")], from: "laptop")
        let removed = try await store.sessions().current.first
        XCTAssertNotNil(removed)
        XCTAssertNil(removed?.project)
    }
}
