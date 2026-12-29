import Foundation
import AgentsProtocol

public typealias ServerId = WireId<Server>

/// A T3 Code server the user paired with.
public struct Server: Codable, Hashable, Sendable {
    public let id: ServerId
    public var name: String
    public var address: URL
    /// Names the server's entry in the Keychain. The credentials themselves never come here.
    public var credentialReference: String

    public init(id: ServerId, name: String, address: URL, credentialReference: String) {
        self.id = id
        self.name = name
        self.address = address
        self.credentialReference = credentialReference
    }
}

/// Names one session among those of all servers. The thread id alone does not: a server's database copied to another machine
/// keeps its ids.
public struct SessionId: Hashable, Codable, Sendable {
    public let server: ServerId
    public let thread: ThreadId

    public init(server: ServerId, thread: ThreadId) {
        self.server = server
        self.thread = thread
    }
}

/// A row of the session list.
public struct SessionSummary: Hashable, Sendable {
    public let id: SessionId
    public let shell: ThreadShell
    public let project: Project?
    public let draft: String?
    /// A run finished since the user last looked, here or in another app.
    public let isUnread: Bool

    public var lastActivityAt: Date { self.shell.lastActivityAt }
}

/// Something an agent waits for the user to decide or to answer.
public struct PendingRequest: Hashable, Sendable {
    /// May be a session that lives inside another one, such as a subagent, and so is in no list.
    public let session: SessionId
    public let title: String
    /// Its text and options are in the session's `SessionContent.rows`.
    public let request: ThreadShell.PendingRequest
}

/// What there is to show of one session.
public struct SessionContent: Codable, Hashable, Sendable {
    public struct Row: Codable, Hashable, Sendable {
        public internal(set) var item: TurnItem
        public let visibility: Open<ProjectedTurnItem.Visibility>
    }

    public internal(set) var thread: AppThread
    public internal(set) var runs: [Run]
    public internal(set) var messages: [Message]
    public internal(set) var plans: [Plan]
    public internal(set) var runtimeRequests: [RuntimeRequest]
    public internal(set) var checkpoints: [Checkpoint]
    /// The conversation, oldest first.
    public internal(set) var rows: [Row]
}

/// What to do with the subscription after its items were taken in.
public enum Applied: Sendable {
    /// Go on.
    case upToDate
    /// Something the server sent earlier is missing, so nothing more of this subscription is taken in. What was there
    /// stays readable. End the subscription and start another one from the store's cursor, which is then nil.
    case needsNewSubscription
    /// The session was deleted on the server, and now is here too. End the subscription.
    case sessionDeleted
}

/// Why the store refused a call.
public enum AgentsStoreError: Error {
    /// The server was removed, or never added. End its subscriptions.
    case unknownServer
}

extension ThreadShell {
    /// In the server's time. `updatedAt` also changes when nothing happened in the session, so it is the last resort.
    var lastActivityAt: Date {
        [self.latestUserMessageAt, self.latestRunStartedAt, self.latestRunCompletedAt].compactMap { $0 }.max() ?? self.updatedAt
    }

    func isUnread(readThrough: Date?) -> Bool {
        guard let completedAt = self.latestRunCompletedAt, self.status.known != .interrupted, self.status.known != .cancelled else {
            return false
        }
        // Never opened anywhere: right after pairing that is most of the list, and none of it is news.
        guard let seen = [self.lastVisitedAt, readThrough].compactMap({ $0 }).max() else { return false }
        return completedAt > seen
    }
}
