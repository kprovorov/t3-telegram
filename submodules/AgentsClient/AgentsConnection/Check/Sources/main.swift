import AgentsConnection
import AgentsProtocol
import Foundation

// Pairs with a server and prints its live session list. Reads the link of `t3 pair` as the first line of its input, not as
// an argument, which other programs could see. With `--allow-unencrypted` also over plain http to another machine, where
// others on the network can read all of it. `check.mjs` runs it against a throwaway server; the lines after the first
// are for that:
//
//   new <title>   starts a session in the first project, with the first model
//   expire        makes the access token look expired, so that the next connection renews it
//   suspend, resume

/// Keeps nothing on disk.
final class Store: CredentialStore, @unchecked Sendable {
    private let store = InMemoryCredentialStore()
    private let lock = NSLock()
    private var isExpired = false

    func expire() { self.lock.withLock { self.isExpired = true } }

    func credentials(for server: ServerId) throws -> ServerCredentials? {
        guard let credentials = self.store.credentials(for: server), self.lock.withLock({ self.isExpired }) else {
            return self.store.credentials(for: server)
        }
        var fields = try JSONSerialization.jsonObject(with: credentials.dataToStore()) as! [String: Any]
        fields["expiresAt"] = 0
        return try ServerCredentials(stored: JSONSerialization.data(withJSONObject: fields))
    }

    func setCredentials(_ credentials: ServerCredentials?, for server: ServerId) {
        self.lock.withLock { self.isExpired = false }
        self.store.setCredentials(credentials, for: server)
        say("credentials saved")
    }
}

/// The session list, and how far it goes. `AgentsStore` will keep the real one.
actor SessionList {
    private(set) var cursor: StreamCursor?
    private(set) var projects: [Project] = []
    private var threads: [ThreadId: ThreadShell] = [:]

    func apply(_ item: ShellStreamItem) throws {
        switch item {
        case let .snapshot(snapshot):
            say("snapshot")
            self.projects = snapshot.projects
            self.threads = Dictionary(uniqueKeysWithValues: snapshot.threads.map { ($0.id, $0) })
            self.cursor = StreamCursor(sequence: snapshot.snapshotSequence, eventLogId: snapshot.eventLogId)
        case let .synchronized(eventLogId):
            // New after a restart of the server, whose numbers go on in another run.
            if let eventLogId { self.cursor?.eventLogId = eventLogId }
            say("up to date: \(self.threads.count) sessions")
        case let .projectUpdated(_, project):
            self.projects = self.projects.filter { $0.id != project.id } + [project]
        case let .projectRemoved(_, id):
            self.projects.removeAll { $0.id == id }
        case let .threadUpdated(_, location, thread):
            self.show(thread, isActive: location == .known(.active))
        case let .threadPatched(_, location, id, patch):
            if let thread = self.threads[id] { self.show(try patch.applied(to: thread), isActive: location == .known(.active)) }
        case let .threadRemoved(_, _, id):
            self.threads[id] = nil
        case .repositoryIdentities, .cursor, .unknown:
            break
        }
        if let sequence = item.sequence { self.cursor?.sequence = sequence }
    }

    private func show(_ thread: ThreadShell, isActive: Bool) {
        let old = self.threads.updateValue(thread, forKey: thread.id)
        if !isActive { self.threads[thread.id] = nil }
        guard old?.status != thread.status || old?.title != thread.title else { return }
        switch thread.status {
        case let .known(status): say("session: \(thread.title) [\(status.rawValue)]")
        case let .unknown(status): say("session: \(thread.title) [\(status)]")
        }
    }
}

func say(_ line: String) {
    FileHandle.standardOutput.write(Data("\(line)\n".utf8))
}

func newSession(_ title: String, in list: SessionList, over connection: ServerConnection) async throws {
    guard let project = await list.projects.first else { return say("no project") }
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
            projectId: project.id,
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
let list = SessionList()
Task {
    for await state in await connection.states { say("state: \(state)") }
}
Task {
    do {
        let items = connection.subscribe {
            let cursor = await list.cursor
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
    switch words.first {
    case "new":
        do {
            try await newSession(words.count > 1 ? words[1] : "Hello", in: list, over: connection)
        } catch {
            say("no new session: \(error)")
        }
    case "expire": store.expire()
    case "suspend": await connection.suspend()
    case "resume": await connection.resume()
    default: say("unknown command")
    }
}
await connection.suspend()
