import AgentsConnection
import AgentsProtocol
import AgentsStore
import Foundation

// Pairs with a server and prints its live session list. Reads the link of `t3 pair` as the first line of its input, not as
// an argument, which other programs could see. With `--allow-unencrypted` also over plain http to another machine, where
// others on the network can read all of it. What it stores goes to a temporary folder, or to `--store <path>`. `check.mjs`
// runs it against a throwaway server; the lines after the first are for that:
//
//   new <title>       starts a session in the first project, with the first model
//   open <title>      loads a session into the store
//   look <title>      tells whether the store has its content
//   draft <title>     leaves an unsent draft in it, and `discard <title>` takes that away
//   archive <title>, delete <title>
//   expire            makes the access token look expired, so that the next connection renews it
//   suspend, resume

/// Keeps nothing on disk.
final class Store: CredentialStore, @unchecked Sendable {
    private let store = InMemoryCredentialStore()
    private let lock = NSLock()
    private var isExpired = false

    func expire() { self.lock.withLock { self.isExpired = true } }

    func credentials(for server: AgentsConnection.ServerId) throws -> ServerCredentials? {
        guard let credentials = self.store.credentials(for: server), self.lock.withLock({ self.isExpired }) else {
            return self.store.credentials(for: server)
        }
        var fields = try JSONSerialization.jsonObject(with: credentials.dataToStore()) as! [String: Any]
        fields["expiresAt"] = 0
        return try ServerCredentials(stored: JSONSerialization.data(withJSONObject: fields))
    }

    func setCredentials(_ credentials: ServerCredentials?, for server: AgentsConnection.ServerId) {
        self.lock.withLock { self.isExpired = false }
        self.store.setCredentials(credentials, for: server)
        say("credentials saved")
    }
}

/// What a client keeps of the server, in the real `AgentsStore`, and what changes in it.
actor Sessions {
    private let store: AgentsStore
    private let server: Server
    private let connection: ServerConnection
    private var shown: [SessionId: SessionSummary] = [:]
    /// Also those that are in no list any more.
    private var ids: [String: SessionId] = [:]
    private(set) var project: ProjectId?

    init(server: PairedServer, connection: ServerConnection, folder: URL) async throws {
        self.store = try AgentsStore(directory: folder)
        self.server = Server(
            id: WireId(server.id.description), name: server.label, address: server.address.url(path: "/"),
            credentialReference: server.id.description
        )
        self.connection = connection
        try await self.store.setServer(self.server)
    }

    func cursor() async throws -> StreamCursor? { try await self.store.cursor(of: self.server.id) }

    func apply(_ item: ShellStreamItem) async throws {
        let applied = try await self.store.apply([item], from: self.server.id)
        if case let .snapshot(snapshot) = item {
            say("snapshot")
            self.project = snapshot.projects.first?.id
        }
        try await self.showChanges()
        if case .synchronized = item { say("up to date: \(self.shown.count) sessions") }
        guard case let .needsExistenceCheck(check) = applied else { return }
        do {
            let answer = try await self.connection.call(check.request)
            try await self.store.apply(answer, to: check)
            say("asked for \(check.threads.count) sessions that left the list: \(answer.titles.count) exist")
            try await self.showChanges()
        } catch {
            say("not known which sessions exist: \(error)")
        }
    }

    private func showChanges() async throws {
        var rows: [SessionId: SessionSummary] = [:]
        for await sessions in await self.store.sessions() {
            rows = Dictionary(uniqueKeysWithValues: sessions.map { ($0.id, $0) })
            break
        }
        for (id, row) in rows {
            self.ids[row.shell.title] = id
            let old = self.shown[id]
            if row.isGoneFromServer, old?.isGoneFromServer != true { say("session: \(row.shell.title) is gone from the server, draft: \(row.draft ?? "none")") }
            guard old?.shell.status != row.shell.status || old?.shell.title != row.shell.title else { continue }
            switch row.shell.status {
            case let .known(status): say("session: \(row.shell.title) [\(status.rawValue)]")
            case let .unknown(status): say("session: \(row.shell.title) [\(status)]")
            }
        }
        for (id, row) in self.shown where rows[id] == nil { say("session: \(row.shell.title) left the list") }
        self.shown = rows
    }

    /// Loads a session, so that there is something to keep or to delete.
    func open(_ title: String) async throws {
        let session = try self.id(of: title)
        let cursor = try await self.store.cursor(of: session)
        for try await item in self.connection.subscribe({ SubscribeThread(threadId: session.thread, after: cursor) }) {
            _ = try await self.store.apply([item], to: session)
            if case .synchronized = item { break }
        }
        try await self.look(title)
    }

    func look(_ title: String) async throws {
        for await content in try await self.store.content(of: try self.id(of: title)) {
            return say("content of \(title): \(content == nil ? "none" : "stored")")
        }
    }

    func setDraft(_ text: String?, _ title: String) async throws {
        try await self.store.setDraft(text, for: try self.id(of: title))
        say("draft of \(title): \(text ?? "none")")
        try await self.showChanges()
    }

    func id(of title: String) throws -> SessionId {
        guard let id = self.ids[title] else { throw UnknownSession() }
        return id
    }

    struct UnknownSession: Error {}
}

/// Archives or deletes a session, as another client would. The app has no such command yet.
struct ChangeSession: RPCCall {
    typealias Response = DispatchResult
    static let tag = "orchestration.dispatchCommand"

    let type: String
    let commandId = CommandId("command:\(UUID().uuidString)")
    let threadId: ThreadId
}

func say(_ line: String) {
    FileHandle.standardOutput.write(Data("\(line)\n".utf8))
}

func newSession(_ title: String, in list: Sessions, over connection: ServerConnection) async throws {
    guard let project = await list.project else { return say("no project") }
    for try await event in connection.subscribe({ SubscribeServerConfig() }) {
        let providers: [Provider]
        switch event {
        case let .snapshot(config): providers = config.providers
        case let .providers(all): providers = all
        case .unknown: continue
        }
        guard let provider = providers.first(where: { $0.status == .known(.ready) && !$0.models.isEmpty }) else { continue }
        let answer = try await connection.call(LaunchThread(
            commandId: CommandId("command:\(UUID().uuidString)"),
            threadId: ThreadId("thread:\(UUID().uuidString)"),
            projectId: project,
            title: title,
            modelSelection: ModelSelection(instanceId: provider.instanceId, model: provider.models[0].slug),
            runtimeMode: .approvalRequired,
            workspaceStrategy: .root(),
            initialMessage: LaunchThread.InitialMessage(messageId: MessageId("message:\(UUID().uuidString)"), text: title)
        ))
        return say("started: \(answer.projection.thread.title)")
    }
}

guard let link = readLine().flatMap(PairingLink.init) else {
    say("The first line of the input must be the link that `t3 pair` prints.")
    exit(2)
}
#if os(Linux)
let transport = LinuxTransport()
#else
let transport = URLSessionTransport()
#endif
let store = Store()
let server: PairedServer
do {
    server = try await link.pair(
        as: DeviceDescription(label: "agents-check", type: .bot),
        credentials: store,
        allowingUnencryptedConnection: CommandLine.arguments.contains("--allow-unencrypted"),
        transport: transport
    )
} catch ServerError.unencryptedConnection {
    say("not paired: the connection would not be encrypted. Add --allow-unencrypted if you trust the network.")
    exit(1)
} catch {
    say("not paired: \(error)")
    exit(1)
}
say("paired with \(server.label)")

let connection = ServerConnection(server: server, credentials: store, transport: transport)
let chosen = CommandLine.arguments.firstIndex(of: "--store").map { URL(fileURLWithPath: CommandLine.arguments[$0 + 1]) }
let folder = chosen ?? FileManager.default.temporaryDirectory.appendingPathComponent("agents-check-\(UUID().uuidString)")
let list = try await Sessions(server: server, connection: connection, folder: folder)
Task {
    for await state in await connection.states { say("state: \(state)") }
}
Task {
    do {
        let items = connection.subscribe {
            let cursor = try await list.cursor()
            say(cursor == nil ? "asking for the whole list" : "asking for what is new")
            return SubscribeShell(after: cursor)
        }
        for try await item in items { try await list.apply(item) }
        say("the list ended")
    } catch {
        say("the list failed: \(error)")
    }
}
await connection.resume()

// `readLine` blocks, so not on a thread that the tasks above need.
let commands = AsyncStream<String> { continuation in
    Thread.detachNewThread {
        while let line = readLine() { continuation.yield(line) }
        continuation.finish()
    }
}
for await command in commands {
    let words = command.split(separator: " ", maxSplits: 1).map(String.init)
    let title = words.count > 1 ? words[1] : "Hello"
    do {
        switch words.first {
        case "new": try await newSession(title, in: list, over: connection)
        case "open": try await list.open(title)
        case "look": try await list.look(title)
        case "draft": try await list.setDraft("Unsent", title)
        case "discard": try await list.setDraft(nil, title)
        case let change? where change == "archive" || change == "delete":
            _ = try await connection.call(ChangeSession(type: "thread.\(change)", threadId: try await list.id(of: title).thread))
            say("\(change)d: \(title)")
        case "expire": store.expire()
        case "suspend": await connection.suspend()
        case "resume": await connection.resume()
        default: say("unknown command")
        }
    } catch {
        say("failed: \(command): \(error)")
    }
}
await connection.suspend()
if chosen == nil { try? FileManager.default.removeItem(at: folder) }
