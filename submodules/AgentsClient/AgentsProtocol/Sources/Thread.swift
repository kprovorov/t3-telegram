import Foundation

// One session, opened: `OrchestrationV2ThreadStreamItem` and what it holds, in T3 Code's `orchestrationV2.ts`.

public typealias RunId = WireId<Run>
public typealias MessageId = WireId<Message>
public typealias PlanId = WireId<Plan>
public typealias CheckpointId = WireId<Checkpoint>
public typealias RuntimeRequestId = WireId<RuntimeRequest>

/// Follows one session. The stream starts as `SubscribeShell`'s does.
public struct SubscribeThread: RPCStream {
    public typealias Item = ThreadStreamItem
    public static let tag = "orchestration.subscribeThread"

    private let threadId: ThreadId
    private let afterSequence: Int?
    private let eventLogId: String?
    private let requestCompletionMarker = true
    /// Asks for `textDelta`. Without it every piece of a reply repeats all of its text.
    private let acceptTextDeltas = true

    public init(threadId: ThreadId, after cursor: StreamCursor? = nil) {
        self.threadId = threadId
        self.afterSequence = cursor?.sequence
        self.eventLogId = cursor?.eventLogId
    }
}

public enum ThreadStreamItem: Sendable {
    case snapshot(ThreadSnapshot)
    case synchronized(eventLogId: String?)
    case event(sequence: Int, ThreadEvent)
    case textDelta(TextDelta)
    case unknown(kind: String, sequence: Int?)

    /// Where to resume after this item, also when it, or the event in it, is `unknown`.
    public var sequence: Int? {
        switch self {
        case let .snapshot(snapshot): return snapshot.snapshotSequence
        case .synchronized: return nil
        case let .event(sequence, _): return sequence
        case let .textDelta(delta): return delta.sequence
        case let .unknown(_, sequence): return sequence
        }
    }
}

extension ThreadStreamItem: Decodable {
    private enum CodingKeys: String, CodingKey {
        case kind, sequence, event, eventLogId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .kind)
        switch kind {
        case "snapshot":
            self = .snapshot(try ThreadSnapshot(from: decoder))
        case "synchronized":
            self = .synchronized(eventLogId: try container.decodeIfPresent(String.self, forKey: .eventLogId))
        case "event":
            self = .event(
                sequence: try container.decode(Int.self, forKey: .sequence),
                try container.decode(ThreadEvent.self, forKey: .event)
            )
        case "text-delta":
            self = .textDelta(try TextDelta(from: decoder))
        default:
            self = .unknown(kind: kind, sequence: try container.decodeIfPresent(Int.self, forKey: .sequence))
        }
    }
}

public struct ThreadSnapshot: Decodable, Sendable {
    public let snapshotSequence: Int
    public let projection: ThreadProjection
}

/// Everything there is to show of a session.
public struct ThreadProjection: Decodable, Sendable {
    public let thread: AppThread
    public let runs: [Run]
    public let messages: [Message]
    public let plans: [Plan]
    public let runtimeRequests: [RuntimeRequest]
    public let checkpoints: [Checkpoint]
    /// The rows of the session, in order.
    public let visibleTurnItems: [ProjectedTurnItem]
    public let updatedAt: Date
}

/// A session's own settings. Its state is in `runs`.
public struct AppThread: Decodable, Hashable, Sendable {
    public let id: ThreadId
    public let projectId: ProjectId
    public let title: String
    public let modelSelection: ModelSelection
    public let runtimeMode: Open<RuntimeMode>
    public let interactionMode: Open<InteractionMode>
    public let branch: String?
    public let worktreePath: String?
    public let lineage: ThreadLineage
    public let createdAt: Date
    public let updatedAt: Date
    public let archivedAt: Date?
    public let deletedAt: Date?
}

/// One turn: a message to the agent and all it does until it is done.
public struct Run: Decodable, Hashable, Sendable {
    /// Also the status of a session, which is that of its latest run. Only a session can be `idle`.
    public enum Status: String, Sendable, CaseIterable {
        case idle
        case preparing
        case queued
        case starting
        case running
        case waiting
        case completed
        case interrupted
        case failed
        case cancelled
        case rolledBack = "rolled_back"
    }

    public let id: RunId
    /// Counts from 1. `GetTurnDiff` takes these numbers.
    public let ordinal: Int
    public let status: Open<Status>
    public let userMessageId: MessageId
    public let modelSelection: ModelSelection
    public let queuePosition: Int?
    public let requestedAt: Date
    public let startedAt: Date?
    public let completedAt: Date?
}

public struct Message: Decodable, Hashable, Sendable {
    public enum Role: String, Sendable, CaseIterable {
        case user
        case assistant
        case system
    }

    public let id: MessageId
    public let runId: RunId?
    public let role: Open<Role>
    public var text: String
    public let attachments: [Attachment]
    public var streaming: Bool
    public let createdAt: Date
    public let updatedAt: Date
}

/// A file already uploaded to the server.
public struct Attachment: Codable, Hashable, Sendable {
    /// `image`, `file`, or a type of a newer server.
    public let type: String
    public let id: String
    public let name: String
    public let mimeType: String
    /// Capped at the limit older clients accept; `fullSizeBytes` is then the real size.
    public let sizeBytes: Int
    public let fullSizeBytes: Int?
}

/// A plan the agent wrote, for approval (`proposed_plan`) or as its own to-do list (`todo_list`).
public struct Plan: Decodable, Hashable, Sendable {
    public enum Kind: String, Sendable, CaseIterable {
        case proposedPlan = "proposed_plan"
        case todoList = "todo_list"
    }

    public enum Status: String, Sendable, CaseIterable {
        case draft
        case active
        case completed
        case superseded
    }

    public let id: PlanId
    public let runId: RunId?
    public let kind: Open<Kind>
    public let status: Open<Status>
    /// Of a proposed plan.
    public var markdown: String?
    /// Of a to-do list.
    public let steps: [PlanStep]?
}

public struct PlanStep: Decodable, Hashable, Sendable {
    public enum Status: String, Sendable, CaseIterable {
        case pending
        case running
        case completed
    }

    public let id: String
    public let text: String
    public let status: Open<Status>
}

/// Something the agent waits for the user to decide or to answer. Answer it with `RespondToRequest`.
public struct RuntimeRequest: Decodable, Hashable, Sendable {
    public enum Kind: String, Sendable, CaseIterable {
        case command
        case fileRead = "file-read"
        case fileChange = "file-change"
        case mcpElicitation = "mcp-elicitation"
        case permission
        case dynamicToolCall = "dynamic_tool_call"
        case userInput = "user_input"
        case authRefresh = "auth_refresh"
    }

    public enum Status: String, Sendable, CaseIterable {
        case pending
        case resolved
        case expired
        case cancelled
    }

    public struct ResponseCapability: Decodable, Hashable, Sendable {
        public enum Kind: String, Sendable, CaseIterable {
            case live
            case message
            /// The agent is gone, so no answer can reach it.
            case notResumable = "not_resumable"
        }

        public let type: Open<Kind>
        public let reason: String?
    }

    public let id: RuntimeRequestId
    public let kind: Open<Kind>
    public let status: Open<Status>
    public let responseCapability: ResponseCapability
    public let createdAt: Date
    public let resolvedAt: Date?
    public let decision: Open<ApprovalDecision>?
    /// Keyed by the id of the question.
    public let answers: [String: JSONValue]?
}

public enum ApprovalDecision: String, Codable, Sendable, CaseIterable {
    case accept
    case acceptForSession
    case acceptAlways
    case decline
    case cancel
}

/// The files as they were after a run.
public struct Checkpoint: Decodable, Hashable, Sendable {
    public enum Status: String, Sendable, CaseIterable {
        case ready
        case missing
        case error
        case stale
    }

    public let id: CheckpointId
    public let runId: RunId?
    /// The `ordinal` of the run, or nil for the state before the first one.
    public let appRunOrdinal: Int?
    public let status: Open<Status>
    /// What the run changed.
    public let files: [FileSummary]
    public let capturedAt: Date
}

public struct FileSummary: Decodable, Hashable, Sendable {
    public let path: String
    /// Such as `modified`.
    public let kind: String
    public let additions: Int
    public let deletions: Int

    public init(path: String, kind: String, additions: Int, deletions: Int) {
        self.path = path
        self.kind = kind
        self.additions = additions
        self.deletions = deletions
    }
}

/// A change to a session. Each one carries the whole new state of the thing it is about.
public struct ThreadEvent: Decodable, Sendable {
    public enum Content: Sendable {
        /// Any `thread.*` event: created, renamed, archived, deleted, switched to another model and so on.
        case threadUpdated(AppThread)
        case runUpdated(Run)
        case messageUpdated(Message)
        case turnItemUpdated(TurnItem)
        case planUpdated(Plan)
        case runtimeRequestUpdated(RuntimeRequest)
        case checkpointCaptured(Checkpoint)
        /// An event of a newer server, one this module has no use for, or one it could not read.
        case unknown(type: String, payload: JSONValue)
    }

    public let threadId: ThreadId
    public let occurredAt: Date
    public let content: Content

    private enum CodingKeys: String, CodingKey {
        case threadId, occurredAt, type, payload
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.threadId = try container.decode(ThreadId.self, forKey: .threadId)
        self.occurredAt = try container.decode(Date.self, forKey: .occurredAt)

        let type = try container.decode(String.self, forKey: .type)
        func payload<T: Decodable>(_ make: (T) -> Content) -> Content? {
            (try? container.decode(T.self, forKey: .payload)).map(make)
        }
        let content: Content?
        switch type {
        case "run.created", "run.updated": content = payload(Content.runUpdated)
        case "message.updated": content = payload(Content.messageUpdated)
        case "turn-item.updated": content = payload(Content.turnItemUpdated)
        case "plan.updated": content = payload(Content.planUpdated)
        case "runtime-request.updated": content = payload(Content.runtimeRequestUpdated)
        case "checkpoint.captured": content = payload(Content.checkpointCaptured)
        // Nearly all of them carry the session; the few that do not end up as unknown.
        case _ where type.hasPrefix("thread."): content = payload(Content.threadUpdated)
        default: content = nil
        }
        let raw = try container.decodeIfPresent(JSONValue.self, forKey: .payload)
        self.content = content ?? .unknown(type: type, payload: raw ?? .null)
    }
}

/// More text at the end of a message, a turn item or a plan that is still being written.
public struct TextDelta: Decodable, Hashable, Sendable {
    public enum Target: Hashable, Sendable {
        case message(MessageId)
        case turnItem(TurnItemId)
        case plan(PlanId)
        case unknown(String)
    }

    public let sequence: Int
    public let target: Target
    /// The turn item that shows the same message or plan, and grows with it.
    public let mirrorItemId: TurnItemId?
    /// How long the text already is, in UTF-16 units.
    public let offset: Int
    public let chunk: String
    /// The text is complete with this piece.
    public let isLast: Bool
    public let occurredAt: Date

    /// The text with this piece added, or nil if something is missing in between. Subscribe again then.
    public func applied(to text: String) -> String? {
        text.utf16.count == self.offset ? text + self.chunk : nil
    }

    private enum CodingKeys: String, CodingKey {
        case sequence, target, id, mirrorItemId, offset, chunk, done, occurredAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.sequence = try container.decode(Int.self, forKey: .sequence)
        let id = try container.decode(String.self, forKey: .id)
        switch try container.decode(String.self, forKey: .target) {
        case "message": self.target = .message(MessageId(id))
        case "turn-item": self.target = .turnItem(TurnItemId(id))
        case "plan": self.target = .plan(PlanId(id))
        case let other: self.target = .unknown(other)
        }
        self.mirrorItemId = try container.decodeIfPresent(TurnItemId.self, forKey: .mirrorItemId)
        self.offset = try container.decode(Int.self, forKey: .offset)
        self.chunk = try container.decode(String.self, forKey: .chunk)
        self.isLast = try container.decodeIfPresent(Bool.self, forKey: .done) ?? false
        self.occurredAt = try container.decode(Date.self, forKey: .occurredAt)
    }
}
