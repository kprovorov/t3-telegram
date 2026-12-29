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
    /// An item of a newer server, or one that could not be read. A snapshot that cannot be read throws instead.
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
        self = try StreamItem.decode(from: decoder, known: Self.known) { .unknown(kind: $0, sequence: $1) }
    }

    private static func known(_ kind: String, _ decoder: Decoder) throws -> ThreadStreamItem? {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch kind {
        case "snapshot":
            return .snapshot(try ThreadSnapshot(from: decoder))
        case "synchronized":
            return .synchronized(eventLogId: try container.decodeIfPresent(String.self, forKey: .eventLogId))
        case "event":
            let sequence = try container.decode(Int.self, forKey: .sequence)
            return .event(sequence: sequence, try container.decode(ThreadEvent.self, forKey: .event))
        case "text-delta":
            return .textDelta(try TextDelta(from: decoder))
        default:
            return nil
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
    @Readable public var runs: [Run]
    @Readable public var messages: [Message]
    @Readable public var plans: [Plan]
    @Readable public var runtimeRequests: [RuntimeRequest]
    @Readable public var checkpoints: [Checkpoint]
    /// The rows of the session, in order.
    @Readable public var visibleTurnItems: [ProjectedTurnItem]
    public let updatedAt: Date
}

/// A session's own settings. Its state is in `runs`.
public struct AppThread: Codable, Hashable, Sendable {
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
public struct Run: Codable, Hashable, Sendable {
    /// Also the status of a session, which is that of its latest run. Only a session can be `idle`.
    public enum Status: String, Sendable {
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

/// What the user or the agent said.
public struct Message: Codable, Hashable, Sendable {
    public enum Role: String, Sendable {
        case user
        case assistant
        case system
    }

    public let id: MessageId
    public let runId: RunId?
    public let role: Open<Role>
    public var text: String
    @Readable public var attachments: [Attachment]
    public var streaming: Bool
    public let createdAt: Date
    public var updatedAt: Date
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
public struct Plan: Codable, Hashable, Sendable {
    public enum Kind: String, Sendable {
        case proposedPlan = "proposed_plan"
        case todoList = "todo_list"
    }

    public enum Status: String, Sendable {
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

public struct PlanStep: Codable, Hashable, Sendable {
    public enum Status: String, Sendable {
        case pending
        case running
        case completed
    }

    public let id: String
    public let text: String
    public let status: Open<Status>
}

/// Something the agent waits for the user to decide or to answer. Answer it with `RespondToRequest`.
public struct RuntimeRequest: Codable, Hashable, Sendable {
    public enum Kind: String, Sendable {
        case command
        case fileRead = "file-read"
        case fileChange = "file-change"
        case mcpElicitation = "mcp-elicitation"
        case permission
        case dynamicToolCall = "dynamic_tool_call"
        case userInput = "user_input"
        case authRefresh = "auth_refresh"
    }

    public enum Status: String, Sendable {
        case pending
        case resolved
        case expired
        case cancelled
    }

    public struct ResponseCapability: Codable, Hashable, Sendable {
        public enum Kind: String, Sendable {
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

public enum ApprovalDecision: String, Codable, Sendable {
    case accept
    case acceptForSession
    case acceptAlways
    case decline
    case cancel
}

/// The files as they were after a run.
public struct Checkpoint: Codable, Hashable, Sendable {
    public enum Status: String, Sendable {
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

public struct FileSummary: Codable, Hashable, Sendable {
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
public enum ThreadEvent: Decodable, Sendable {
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

    public init(from decoder: Decoder) throws {
        let event = try JSONValue(from: decoder)
        let type = event["type"]?.string ?? ""
        let payload = event["payload"] ?? .null
        self = (try? Self.known(type, payload)) ?? .unknown(type: type, payload: payload)
    }

    private static func known(_ type: String, _ payload: JSONValue) throws -> ThreadEvent? {
        switch type {
        case "run.created", "run.updated": return .runUpdated(try payload.decode(Run.self))
        case "message.updated": return .messageUpdated(try payload.decode(Message.self))
        case "turn-item.updated": return .turnItemUpdated(try payload.decode(TurnItem.self))
        case "plan.updated": return .planUpdated(try payload.decode(Plan.self))
        case "runtime-request.updated": return .runtimeRequestUpdated(try payload.decode(RuntimeRequest.self))
        case "checkpoint.captured": return .checkpointCaptured(try payload.decode(Checkpoint.self))
        // Nearly all of them carry the session; the few that do not end up as unknown.
        case _ where type.hasPrefix("thread."): return .threadUpdated(try payload.decode(AppThread.self))
        default: return nil
        }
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
    /// When the text itself changed, a little before `occurredAt`. A snapshot has this as the target's `updatedAt`.
    public let updatedAt: Date
    /// The same of the turn item that grows with it.
    public let mirrorUpdatedAt: Date

    /// The text with this piece added, or nil if something is missing in between. Subscribe again then.
    public func applied(to text: String) -> String? {
        text.utf16.count == self.offset ? text + self.chunk : nil
    }

    private enum CodingKeys: String, CodingKey {
        case sequence, target, id, mirrorItemId, offset, chunk, done, occurredAt, updatedAt, mirrorUpdatedAt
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
        self.updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt) ?? self.occurredAt
        self.mirrorUpdatedAt = try container.decodeIfPresent(Date.self, forKey: .mirrorUpdatedAt) ?? self.updatedAt
    }
}
