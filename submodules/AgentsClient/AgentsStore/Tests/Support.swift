import Foundation
import XCTest
import AgentsProtocol
@testable import AgentsStore

/// The items the server sent in one of `AgentsProtocol`'s recordings, for the n-th subscription to a stream.
func recorded<Stream: RPCStream>(_: Stream.Type, in name: String, _ index: Int = 0) throws -> [Stream.Item] {
    var requestIds: [RequestId] = []
    var items: [Stream.Item] = []
    for entry in try recordedFrames(in: name) {
        let frame = try XCTUnwrap(entry["frame"])
        if entry["from"]?.string == "server" {
            for case let .chunk(id, values) in try ServerMessage.decode(frame: JSONEncoder().encode(frame))
            where requestIds.count > index && requestIds[index] == id {
                items += try values.map(Stream.item(from:))
            }
        } else if frame["tag"]?.string == Stream.tag, let id = frame["id"]?.string {
            requestIds.append(RequestId(id))
        }
    }
    XCTAssertFalse(items.isEmpty, "nothing recorded")
    return items
}

/// What the server answered to the first of these calls in a recording.
func recordedAnswer<Call: RPCCall>(to _: Call.Type, in name: String) throws -> Call.Response {
    var id: RequestId?
    for entry in try recordedFrames(in: name) {
        if entry["from"]?.string == "server" {
            for case let .exit(answered, .success(value)) in try ServerMessage.decode(frame: JSONEncoder().encode(entry["frame"]))
            where answered == id {
                return try value.decode(Call.Response.self)
            }
        } else if id == nil, entry["frame"]?["tag"]?.string == Call.tag {
            id = entry["frame"]?["id"]?.string.map { RequestId($0) }
        }
    }
    throw CocoaError(.coderValueNotFound)
}

private func recordedFrames(in name: String) throws -> [JSONValue] {
    let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("AgentsProtocol/Tests/Fixtures/\(name).json")
    return try XCTUnwrap(JSONValue(parsing: Data(contentsOf: url)).array)
}

func item<Stream: RPCStream>(_: Stream.Type, _ text: String) throws -> Stream.Item {
    try Stream.item(from: JSONValue(parsing: Data(text.utf8)))
}

extension StoreTestCase {
    static let laptop = Server(id: "laptop", name: "Laptop", address: URL(string: "http://laptop:1")!, credentialReference: "key-1")
    static let studio = Server(id: "studio", name: "Studio", address: URL(string: "http://studio:1")!, credentialReference: "key-2")
}

/// Gives every test a folder of its own, and stores that outlive nothing but it.
class StoreTestCase: XCTestCase {
    private(set) var directory: URL!

    override func setUpWithError() throws {
        self.directory = FileManager.default.temporaryDirectory.appendingPathComponent("AgentsStoreTests-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: self.directory)
    }

    /// As after a start of the app: whatever an earlier store did not save is gone.
    func reopenStore() throws -> AgentsStore {
        // No test waits for the store to save by itself, but one that tests just that.
        try AgentsStore(directory: self.directory, saveDelay: 3600)
    }

    func openStore(with servers: Server...) async throws -> AgentsStore {
        let store = try self.reopenStore()
        for server in servers { try await store.setServer(server) }
        return store
    }

    /// Every file in the store's folder.
    func files() throws -> [URL] {
        let all = FileManager.default.enumerator(at: self.directory, includingPropertiesForKeys: nil)?.allObjects as? [URL]
        return try XCTUnwrap(all).filter { !$0.hasDirectoryPath }
    }

    /// Puts sessions into the list as a snapshot at sequence 200.
    func list(_ sessions: [ThreadShell], in store: AgentsStore, from server: ServerId) async throws {
        let applied = try await store.apply([.snapshot(try snapshot(of: sessions, at: 200))], from: server)
        XCTAssertEqual(applied, .upToDate)
    }
}

func snapshot(
    of sessions: [ThreadShell], archived: [ThreadShell] = [], at sequence: Int, eventLogId: String = recordedLog
) throws -> ShellSnapshot {
    try JSONValue.object([
        "snapshotSequence": .integer(Int64(sequence)), "eventLogId": .string(eventLogId),
        "projects": .array([]), "threads": JSONValue(encoding: sessions), "archivedThreads": JSONValue(encoding: archived),
    ]).decode(ShellSnapshot.self)
}

extension AsyncStream where Element: Sendable {
    /// What an observer that starts now sees first.
    var current: Element {
        get async throws { try await Watcher(self).next() }
    }
}

// Ids and sequences are new in every recording, so tests take them from there.

/// The session of the recordings `streamed-reply` and `approval`.
let greeting = recordedSession("approval")

/// The log that `approval` counts in, and every recording made in one go with it.
let recordedLog: String = {
    for case let .synchronized(eventLogId?) in try! recorded(SubscribeThread.self, in: "approval") { return eventLogId }
    fatalError("the recording names no log")
}()

func recordedSession(_ name: String) -> SessionId {
    guard case let .snapshot(snapshot)? = try! recorded(SubscribeThread.self, in: name).first else { fatalError("no snapshot") }
    return SessionId(server: "laptop", thread: snapshot.projection.thread.id)
}

extension ThreadStreamItem {
    var isChange: Bool {
        switch self {
        case .event, .textDelta: return true
        case .snapshot, .synchronized, .unknown: return false
        }
    }

    var isText: Bool { if case .textDelta = self { return true } else { return false } }
}

/// What the server sends to whoever has the session of these items open when it is deleted.
func deletion(in items: [ThreadStreamItem]) throws -> ThreadStreamItem {
    guard case let .snapshot(snapshot)? = items.first else { throw CocoaError(.coderInvalidValue) }
    var thread = try JSONValue(encoding: snapshot.projection.thread).decode([String: JSONValue].self)
    thread["deletedAt"] = "2026-12-30T00:00:00.000Z"
    return .event(sequence: lastSequence(of: items) + 1, .threadUpdated(try JSONValue.object(thread).decode(AppThread.self)))
}

/// Where a client is that has taken in all of these.
func lastSequence(of items: [ThreadStreamItem]) -> Int { items.compactMap(\.sequence).max() ?? 0 }

/// A session list row as recorded, but for some fields.
func shell(_ id: ThreadId, _ changes: String = "{}") throws -> ThreadShell {
    guard case let .snapshot(snapshot) = try recorded(SubscribeShell.self, in: "session-list", 1)[0] else {
        throw CocoaError(.coderInvalidValue)
    }
    let thread = try XCTUnwrap(snapshot.threads.first { $0.id == greeting.thread })
    let renamed = try JSONValue(parsing: Data(#"{"id":"\#(id)"}"#.utf8)).decode(ThreadShellPatch.self).applied(to: thread)
    return try JSONValue(parsing: Data(changes.utf8)).decode(ThreadShellPatch.self).applied(to: renamed)
}

/// Reads a stream value by value, and fails a test that would wait for ever.
final class Watcher<Element: Sendable> {
    private let values: AsyncStream<Element>

    init(_ values: AsyncStream<Element>) { self.values = values }

    func next(file: StaticString = #filePath, line: UInt = #line) async throws -> Element {
        let values = self.values
        let reader = Task { () -> Element? in
            var iterator = values.makeAsyncIterator()
            return await iterator.next()
        }
        let alarm = Task {
            try await Task.sleep(nanoseconds: 10_000_000_000)
            reader.cancel()
        }
        defer { alarm.cancel() }
        let value = await reader.value
        return try XCTUnwrap(value, "nothing new after 10 seconds", file: file, line: line)
    }
}
