import Foundation

// The live session list: `OrchestrationV2ShellStreamItem` and what it holds, in T3 Code's `orchestrationV2.ts`.

public typealias ThreadId = WireId<ThreadShell>
public typealias ProjectId = WireId<Project>

/// How far a client has followed a stream.
public struct StreamCursor: Hashable, Codable, Sendable {
    public var sequence: Int
    /// The server run `sequence` counts in. A server restored from a backup reuses numbers, so the two travel together.
    public var eventLogId: String?

    public init(sequence: Int, eventLogId: String?) {
        self.sequence = sequence
        self.eventLogId = eventLogId
    }
}

/// Follows the sessions and projects of a server.
///
/// Without a cursor the stream starts with a `snapshot`; with one it starts with what changed since, or with a `snapshot`
/// if the server cannot tell. Either way `synchronized` marks the point from which items are live.
public struct SubscribeShell: RPCStream {
    public typealias Item = ShellStreamItem
    public static let tag = "orchestration.subscribeShell"

    private let afterSequence: Int?
    private let eventLogId: String?
    private let requestCompletionMarker = true
    /// Asks for `threadPatched` and `cursor`. Without it every change repeats the whole session.
    private let acceptShellDeltas = true

    public init(after cursor: StreamCursor? = nil) {
        self.afterSequence = cursor?.sequence
        self.eventLogId = cursor?.eventLogId
    }
}

public enum ShellStreamItem: Hashable, Sendable {
    public enum Location: String, Sendable {
        case active
        case archive
    }

    case snapshot(ShellSnapshot)
    /// Projects as in the last snapshot, now with their `repositoryIdentity`. Never a new list of projects.
    case repositoryIdentities([Project])
    /// `throughSequence` is how far the replay went, also over changes that are not for the list. Nil if there was none.
    case synchronized(eventLogId: String?, throughSequence: Int?)
    /// Nothing to show changed, but the cursor moved.
    case cursor(sequence: Int)
    case projectUpdated(sequence: Int, Project)
    case projectRemoved(sequence: Int, ProjectId)
    case threadUpdated(sequence: Int, Open<Location>, ThreadShell)
    case threadPatched(sequence: Int, Open<Location>, ThreadId, ThreadShellPatch)
    case threadRemoved(sequence: Int, Open<Location>, ThreadId)
    /// An item of a newer server, or one that could not be read. A snapshot that cannot be read throws instead.
    case unknown(kind: String, sequence: Int?)

    /// Where to resume after this item, also when it is `unknown`.
    public var sequence: Int? {
        switch self {
        case let .snapshot(snapshot): return snapshot.snapshotSequence
        case .repositoryIdentities: return nil
        case let .synchronized(_, sequence): return sequence
        case let .cursor(sequence), let .projectUpdated(sequence, _), let .projectRemoved(sequence, _),
             let .threadUpdated(sequence, _, _), let .threadPatched(sequence, _, _, _), let .threadRemoved(sequence, _, _):
            return sequence
        case let .unknown(_, sequence): return sequence
        }
    }
}

extension ShellStreamItem: Decodable {
    private enum CodingKeys: String, CodingKey {
        case kind, sequence, location, snapshot, resolvedRepositoryIdentityRoots, eventLogId, project, projectId, thread, threadId, patch
        case throughSequence
    }

    public init(from decoder: Decoder) throws {
        self = try StreamItem.decode(from: decoder, known: Self.known) { .unknown(kind: $0, sequence: $1) }
    }

    private static func known(_ kind: String, _ decoder: Decoder) throws -> ShellStreamItem? {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func field<T: Decodable>(_ key: CodingKeys) throws -> T { try container.decode(T.self, forKey: key) }

        switch kind {
        case "snapshot":
            let snapshot: ShellSnapshot = try field(.snapshot)
            let isDetail = container.contains(.resolvedRepositoryIdentityRoots)
            return isDetail ? .repositoryIdentities(snapshot.projects) : .snapshot(snapshot)
        case "synchronized":
            return .synchronized(
                eventLogId: try container.decodeIfPresent(String.self, forKey: .eventLogId),
                throughSequence: try container.decodeIfPresent(Int.self, forKey: .throughSequence)
            )
        case "cursor":
            return .cursor(sequence: try field(.sequence))
        case "project.updated":
            return .projectUpdated(sequence: try field(.sequence), try field(.project))
        case "project.removed":
            return .projectRemoved(sequence: try field(.sequence), try field(.projectId))
        case "thread.updated":
            return .threadUpdated(sequence: try field(.sequence), try field(.location), try field(.thread))
        case "thread.patched":
            return .threadPatched(sequence: try field(.sequence), try field(.location), try field(.threadId), try field(.patch))
        case "thread.removed":
            return .threadRemoved(sequence: try field(.sequence), try field(.location), try field(.threadId))
        default:
            return nil
        }
    }
}

/// The whole session list.
public struct ShellSnapshot: Decodable, Hashable, Sendable {
    public let snapshotSequence: Int
    public let eventLogId: String?
    @Readable public var threads: [ThreadShell]
    @Readable public var archivedThreads: [ThreadShell]
    @Readable public var projects: [Project]
}

/// A folder on the server that sessions work in.
public struct Project: Codable, Hashable, Sendable {
    public let id: ProjectId
    public let title: String
    /// The folder on the server, to pass as `cwd`.
    public let workspaceRoot: String
    public var repositoryIdentity: JSONValue?
    public let defaultModelSelection: ModelSelection?
    public let pinnedAt: Date?
    public let archivedAt: Date?
    public let createdAt: Date
    public let updatedAt: Date
}

/// One session, as the list shows it. Lists leave out those whose `lineage` says they live inside another session.
///
/// The protocol also has `latestVisibleMessage`, but server 0.1.18 always sends `null` there, so it is not typed.
public struct ThreadShell: Codable, Hashable, Sendable {
    /// What the session waits for the user to answer. The question itself is in the session's `RuntimeRequest`.
    public struct PendingRequest: Codable, Hashable, Sendable {
        public let id: RuntimeRequestId
        public let kind: Open<RuntimeRequest.Kind>
        public let createdAt: Date
        /// False if the run goes on without the answer.
        public let blocking: Bool?
    }

    public let id: ThreadId
    public let projectId: ProjectId
    public let title: String
    public let modelSelection: ModelSelection
    public let runtimeMode: Open<RuntimeMode>
    public let interactionMode: Open<InteractionMode>
    public let branch: String?
    public let worktreePath: String?
    public let lineage: ThreadLineage

    public let status: Open<Run.Status>
    public let activeRunId: RunId?
    public let latestRunId: RunId?
    public let latestRunStartedAt: Date?
    public let latestRunCompletedAt: Date?
    public let lastError: String?
    public let pendingRuntimeRequest: PendingRequest?
    public let hasActionableProposedPlan: Bool

    public let latestUserMessageAt: Date?
    public let lastVisitedAt: Date?
    public let createdAt: Date
    public let updatedAt: Date
    public let archivedAt: Date?
    public let settledAt: Date?
    public let snoozedUntil: Date?
    public let pinnedAt: Date?
}

/// Where a session came from.
public struct ThreadLineage: Codable, Hashable, Sendable {
    public enum Relationship: String, Sendable {
        case fork
        case subagent
    }

    public let parentThreadId: ThreadId?
    public let relationshipToParent: Open<Relationship>?
    public let rootThreadId: ThreadId
    public let sideChat: Bool?
    public let workflowStep: Bool?

    /// Subagents, side chats and workflow steps are shown inside their parent, never in a list of sessions.
    public var isListed: Bool {
        self.relationshipToParent?.known != .subagent && self.sideChat != true && self.workflowStep != true
    }
}

/// The changed fields of a `ThreadShell`.
public struct ThreadShellPatch: Decodable, Hashable, Sendable {
    private let fields: [String: JSONValue]

    public init(from decoder: Decoder) throws {
        self.fields = try decoder.singleValueContainer().decode([String: JSONValue].self)
    }

    /// Merged as JSON, since a field that is absent stays as it is while a `null` clears it.
    public func applied(to thread: ThreadShell) throws -> ThreadShell {
        let current = try JSONValue(encoding: thread).decode([String: JSONValue].self)
        return try JSONValue.object(current.merging(self.fields) { $1 }).decode(ThreadShell.self)
    }
}

/// Asks which of these sessions still exist, and what they are called. `threadRemoved` does not tell an archived session from
/// a deleted one; this does.
public struct GetThreadTitles: RPCCall, Hashable {
    public typealias Response = ThreadTitles
    public static let tag = "orchestration.getThreadTitles"

    private let threadIds: [ThreadId]

    public init(threadIds: [ThreadId]) {
        self.threadIds = threadIds
    }
}

/// The sessions among those asked for that exist, archived ones included. Missing are the deleted ones, and those that the
/// server never knew, as after it was restored from a backup.
public struct ThreadTitles: Decodable, Hashable, Sendable {
    public let titles: [ThreadId: String]

    public init(from decoder: Decoder) throws {
        // As a whole or not at all: a title that was left out would look like a deleted session.
        let titles = try decoder.singleValueContainer().decode([String: String].self)
        self.titles = Dictionary(uniqueKeysWithValues: titles.map { (ThreadId($0), $1) })
    }
}

/// Which model of which configured provider to use.
public struct ModelSelection: Codable, Hashable, Sendable {
    public struct Option: Codable, Hashable, Sendable {
        public var id: String
        /// Text or a boolean.
        public var value: JSONValue

        public init(id: String, value: JSONValue) {
            self.id = id
            self.value = value
        }
    }

    public var instanceId: ProviderInstanceId
    public var model: String
    public var options: [Option]?

    public init(instanceId: ProviderInstanceId, model: String, options: [Option]? = nil) {
        self.instanceId = instanceId
        self.model = model
        self.options = options
    }
}

/// What an agent may do without asking.
public enum RuntimeMode: String, Sendable {
    case approvalRequired = "approval-required"
    case autoAcceptEdits = "auto-accept-edits"
    case auto
    case fullAccess = "full-access"
}

/// Whether the agent does the work or only plans it.
public enum InteractionMode: String, Sendable {
    case `default`
    case plan
}
