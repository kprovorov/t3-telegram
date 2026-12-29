import XCTest
import AgentsProtocol
@testable import AgentsStore

/// What is there after a restart, and from where the streams go on.
final class ResumeTests: StoreTestCase {
    func testAfterARestartEverythingIsReadableAndResumable() async throws {
        let store = try await self.openStore(with: Self.laptop)
        let list = try recorded(SubscribeShell.self, in: "session-list")
        let items = try recorded(SubscribeThread.self, in: "approval")
        _ = try await store.apply(list, from: "laptop")
        _ = try await store.apply(items, to: greeting)
        let sessions = try await store.sessions().current
        let content = try await store.content(of: greeting).current
        try await store.save()

        let restarted = try self.reopenStore()
        let servers = try await restarted.servers().current
        let sessionsAgain = try await restarted.sessions().current
        let contentAgain = try await restarted.content(of: greeting).current
        let listCursor = try await restarted.cursor(of: "laptop")
        let cursor = try await restarted.cursor(of: greeting)
        XCTAssertEqual(servers, [Self.laptop])
        XCTAssertEqual(sessionsAgain, sessions)
        XCTAssertEqual(contentAgain, content)
        XCTAssertEqual(listCursor, StreamCursor(sequence: list.compactMap(\.sequence).max()!, eventLogId: recordedLog))
        XCTAssertEqual(cursor, StreamCursor(sequence: lastSequence(of: items), eventLogId: recordedLog))
    }

    /// At whatever point the app is killed, the state is the one of its cursor, and the rest of the stream completes it.
    func testACrashLosesOnlyWhatTheServerSendsAgain() async throws {
        // The second recording goes on where the first one ends.
        let items = try recorded(SubscribeThread.self, in: "streamed-reply")
            + recorded(SubscribeThread.self, in: "approval").filter(\.isChange)
        let whole = try await self.openStore(with: Self.studio)
        let there = SessionId(server: "studio", thread: greeting.thread)
        _ = try await whole.apply(items, to: there)
        let expected = try await whole.content(of: there).current

        for saved in stride(from: 2, to: items.count, by: 7) {
            let store = try await self.openStore(with: Self.laptop)
            _ = try await store.apply(Array(items[..<saved]), to: greeting)
            try await store.save()
            let before = try await store.content(of: greeting).current
            _ = try await store.apply(Array(items[saved...]), to: greeting)

            let restarted = try self.reopenStore()
            let content = try await restarted.content(of: greeting).current
            let cursor = try await restarted.cursor(of: greeting)
            XCTAssertEqual(content, before)
            XCTAssertEqual(cursor, StreamCursor(sequence: lastSequence(of: Array(items[..<saved])), eventLogId: recordedLog))

            let resumed = items.filter { ($0.sequence ?? 0) > cursor!.sequence }
            _ = try await restarted.apply(resumed + [.synchronized(eventLogId: nil)], to: greeting)
            let after = try await restarted.content(of: greeting).current
            let end = try await restarted.cursor(of: greeting)
            XCTAssertEqual(after, expected, "saved after \(saved) items")
            XCTAssertEqual(end, StreamCursor(sequence: lastSequence(of: items), eventLogId: recordedLog))
            try await restarted.removeServer("laptop")
        }
    }

    /// A session's snapshot does not say which log its number counts in, so without `synchronized` it is no place to resume.
    func testASessionIsNotResumedBeforeItsLogIsKnown() async throws {
        let store = try await self.openStore(with: Self.laptop)
        let items = try recorded(SubscribeThread.self, in: "approval")
        _ = try await store.apply(items.filter { if case .synchronized = $0 { return false } else { return true } }, to: greeting)
        try await store.save()
        let restarted = try self.reopenStore()
        let cursor = try await restarted.cursor(of: greeting)
        let content = try await restarted.content(of: greeting).current
        XCTAssertNil(cursor)
        XCTAssertNotNil(content)
    }

    /// The server was restored from a backup or set up anew: it counts in another log, from a lower number.
    func testAServerWithAnotherLogReplacesWhatWasThere() async throws {
        let store = try await self.openStore(with: Self.laptop)
        try await self.list([try shell("a"), try shell("b")], in: store, from: "laptop")
        _ = try await store.apply(try recorded(SubscribeThread.self, in: "approval"), to: greeting)

        _ = try await store.apply([
            .snapshot(try snapshot(of: [try shell("b")], at: 3, eventLogId: "new")),
            .synchronized(eventLogId: nil, throughSequence: nil),
            .threadUpdated(sequence: 4, .known(.active), try shell("c")),
        ], from: "laptop")
        let earlier = try recorded(SubscribeThread.self, in: "streamed-reply")
        let change = try XCTUnwrap(earlier.first(where: \.isChange))
        let applied = try await store.apply([earlier[0], .synchronized(eventLogId: "new"), change], to: greeting)
        XCTAssertEqual(applied, .upToDate)

        let listed = try await store.sessions().current.map(\.id.thread)
        let listCursor = try await store.cursor(of: "laptop")
        let content = try await store.content(of: greeting).current
        let cursor = try await store.cursor(of: greeting)
        XCTAssertEqual(Set(listed), ["b", "c"])
        XCTAssertEqual(listCursor, StreamCursor(sequence: 4, eventLogId: "new"))
        XCTAssertEqual(content?.messages.count, 1)
        XCTAssertEqual(cursor, StreamCursor(sequence: change.sequence!, eventLogId: "new"))
    }

    /// Every start of the server opens a new log that still knows the old numbers, and `synchronized` names it. The server
    /// accepts the old name only up to where that log ended, so keeping it would end in loading everything again.
    func testTheLogMayChangeWithoutASnapshot() async throws {
        let store = try await self.openStore(with: Self.laptop)
        try await self.list([try shell("a")], in: store, from: "laptop")
        let items = try recorded(SubscribeThread.self, in: "approval")
        _ = try await store.apply(items, to: greeting)
        try await store.save()

        // First with something new before it, then with nothing but the name.
        _ = try await store.apply([.cursor(sequence: 210), .synchronized(eventLogId: "next", throughSequence: nil)], from: "laptop")
        _ = try await store.apply([ThreadStreamItem.synchronized(eventLogId: "next")], to: greeting)
        try await store.save()
        for store in [store, try self.reopenStore()] {
            let listCursor = try await store.cursor(of: "laptop")
            let cursor = try await store.cursor(of: greeting)
            let sessions = try await store.sessions().current
            let content = try await store.content(of: greeting).current
            XCTAssertEqual(listCursor, StreamCursor(sequence: 210, eventLogId: "next"))
            XCTAssertEqual(cursor, StreamCursor(sequence: lastSequence(of: items), eventLogId: "next"))
            XCTAssertEqual(sessions.count, 1)
            XCTAssertNotNil(content)
        }
    }

    /// Much of what happens on a server is not for the list. `synchronized` then says how far the replay went, and going on
    /// from there spares the next reconnect the same replay.
    func testAfterAQuietReplayTheListGoesOnFromItsEnd() async throws {
        let store = try await self.openStore(with: Self.laptop)
        _ = try await store.apply(try recorded(SubscribeShell.self, in: "quiet-replay"), from: "laptop")
        let before = try await store.cursor(of: "laptop")
        let replay = try recorded(SubscribeShell.self, in: "quiet-replay", 1)
        guard case let .synchronized(_, throughSequence: end?) = replay.last else { return XCTFail("not a quiet replay") }

        _ = try await store.apply(replay, from: "laptop")
        try await store.save()
        for store in [store, try self.reopenStore()] {
            let cursor = try await store.cursor(of: "laptop")
            XCTAssertEqual(cursor, StreamCursor(sequence: end, eventLogId: before?.eventLogId))
            XCTAssertNotEqual(cursor, before)
            // As the server answers it: nothing is left to replay.
            _ = try await store.apply(try recorded(SubscribeShell.self, in: "quiet-replay", 2), from: "laptop")
            let after = try await store.cursor(of: "laptop")
            XCTAssertEqual(after, cursor)
        }
    }

    func testTheEndOfAReplayNeverMovesTheListBack() async throws {
        let store = try await self.openStore(with: Self.laptop)
        try await self.list([try shell("a")], in: store, from: "laptop")
        _ = try await store.apply([.cursor(sequence: 210), .synchronized(eventLogId: nil, throughSequence: 205)], from: "laptop")
        let cursor = try await store.cursor(of: "laptop")
        XCTAssertEqual(cursor, StreamCursor(sequence: 210, eventLogId: recordedLog))
    }

    func testDamagedOrOutdatedFilesAreLoadedAnewAndTheDraftStays() async throws {
        let version = #""version":\#(StoreFiles.cacheVersion)"#
        let damages: [(inout Data) -> Void] = [
            { $0.removeLast($0.count / 2) },
            { $0 = Data(String(decoding: $0, as: UTF8.self).replacingOccurrences(of: version, with: #""version":0"#).utf8) },
        ]
        for damage in damages {
            let store = try await self.openStore(with: Self.laptop)
            try await self.list([try shell(greeting.thread)], in: store, from: "laptop")
            _ = try await store.apply(try recorded(SubscribeThread.self, in: "approval"), to: greeting)
            try await store.setDraft("Unsent", for: greeting)
            try await store.save()

            var damaged = 0
            for file in try self.files() where try String(contentsOf: file, encoding: .utf8).contains(version) {
                var data = try Data(contentsOf: file)
                damage(&data)
                try data.write(to: file)
                damaged += 1
            }
            XCTAssertEqual(damaged, 2)

            let restarted = try self.reopenStore()
            let listCursor = try await restarted.cursor(of: "laptop")
            let cursor = try await restarted.cursor(of: greeting)
            let content = try await restarted.content(of: greeting).current
            let draft = try await restarted.draft(for: greeting)
            XCTAssertNil(listCursor)
            XCTAssertNil(cursor)
            XCTAssertNil(content)
            XCTAssertEqual(draft, "Unsent")
        }
    }

    /// Before the first unlock after a restart, a phone's files are there but cannot be read.
    func testFilesThatCannotBeReadNowAreNotTakenForEmpty() async throws {
        try XCTSkipIf(getuid() == 0, "root reads everything")
        let store = try await self.openStore(with: Self.laptop)
        try await store.setDraft("Unsent", for: greeting)
        let files = try self.files()
        for file in files { try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path) }
        XCTAssertThrowsError(try self.reopenStore())

        for file in files { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        let draft = try await self.reopenStore().draft(for: greeting)
        XCTAssertEqual(draft, "Unsent")
    }

    func testWhatIsNewIsSavedByItselfAfterAWhile() async throws {
        let store = try AgentsStore(directory: self.directory, saveDelay: 0.05)
        try await store.setServer(Self.laptop)
        try await self.list([try shell("a")], in: store, from: "laptop")
        for _ in 0..<200 {
            if try await self.reopenStore().cursor(of: "laptop") != nil { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("not saved after 10 seconds")
    }

    func testWhatCouldNotBeSavedKeepsNothingElseFromIt() async throws {
        let store = try await self.openStore(with: Self.laptop, Self.studio)
        let laptop = try XCTUnwrap(try self.files().first { try String(contentsOf: $0, encoding: .utf8).contains("key-1") })
            .deletingLastPathComponent()
        let aside = self.directory.appendingPathComponent("aside")
        try FileManager.default.moveItem(at: laptop, to: aside)
        for server in ["laptop", "studio"] as [ServerId] { try await self.list([try shell("a")], in: store, from: server) }

        do {
            try await store.save()
            XCTFail("nothing was thrown")
        } catch {}
        let other = try await self.reopenStore().cursor(of: "studio")
        XCTAssertNotNil(other)

        try FileManager.default.moveItem(at: aside, to: laptop)
        try await store.save()
        let cursor = try await self.reopenStore().cursor(of: "laptop")
        XCTAssertNotNil(cursor)
    }
}
