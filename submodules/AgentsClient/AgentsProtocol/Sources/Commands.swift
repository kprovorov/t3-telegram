import Foundation

// What the user does in a session: `launchThread` and three of the commands of `dispatchCommand`.

public enum Command {}

/// Made up by the client. Sending the same command again with the same id does not run it twice.
public typealias CommandId = WireId<Command>

/// Starts a session, with a first message if there is one.
public struct LaunchThread: RPCCall {
    public struct Response: Decodable, Sendable {
        public let threadId: ThreadId
        public let projection: ThreadProjection
        /// The command had already run, and this is the session it made.
        public let resumed: Bool
    }

    public struct InitialMessage: Encodable, Hashable, Sendable {
        public var messageId: MessageId
        public var text: String
        public var attachments: [Attachment]

        public init(messageId: MessageId, text: String, attachments: [Attachment] = []) {
            self.messageId = messageId
            self.text = text
            self.attachments = attachments
        }
    }

    public static let tag = "orchestration.launchThread"

    public var commandId: CommandId
    private let creationSource = "mobile"
    /// Made up by the client.
    public var threadId: ThreadId
    public var projectId: ProjectId
    public var title: String
    /// Replaces `title` with one written from the first message.
    public var generateTitle: Bool?
    public var modelSelection: ModelSelection
    public var runtimeMode: Open<RuntimeMode>
    public var interactionMode: Open<InteractionMode>
    public var workspaceStrategy: WorkspaceStrategy
    public var initialMessage: InitialMessage?

    public init(
        commandId: CommandId,
        threadId: ThreadId,
        projectId: ProjectId,
        title: String,
        generateTitle: Bool? = nil,
        modelSelection: ModelSelection,
        runtimeMode: RuntimeMode,
        interactionMode: InteractionMode = .default,
        workspaceStrategy: WorkspaceStrategy,
        initialMessage: InitialMessage? = nil
    ) {
        self.commandId = commandId
        self.threadId = threadId
        self.projectId = projectId
        self.title = title
        self.generateTitle = generateTitle
        self.modelSelection = modelSelection
        self.runtimeMode = .known(runtimeMode)
        self.interactionMode = .known(interactionMode)
        self.workspaceStrategy = workspaceStrategy
        self.initialMessage = initialMessage
    }
}

/// Where a new session works.
public enum WorkspaceStrategy: Encodable, Hashable, Sendable {
    /// In the project's own folder, switched to `branch` if one is given.
    case root(branch: String? = nil)
    case existingWorktree(path: String, branch: String? = nil)
    /// In a new worktree made from `baseRef`.
    case worktree(baseRef: String, branch: String? = nil, startFromOrigin: Bool? = nil)

    private enum CodingKeys: String, CodingKey {
        case type, branch, worktreePath, baseRef, startFromOrigin
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .root(branch):
            try container.encode("root", forKey: .type)
            try container.encodeIfPresent(branch, forKey: .branch)
        case let .existingWorktree(path, branch):
            try container.encode("existing_worktree", forKey: .type)
            try container.encode(path, forKey: .worktreePath)
            try container.encodeIfPresent(branch, forKey: .branch)
        case let .worktree(baseRef, branch, startFromOrigin):
            try container.encode("worktree", forKey: .type)
            try container.encode(baseRef, forKey: .baseRef)
            try container.encodeIfPresent(branch, forKey: .branch)
            try container.encodeIfPresent(startFromOrigin, forKey: .startFromOrigin)
        }
    }
}

/// The answer to every command: the sequence of the session's stream at which it took effect.
public struct DispatchResult: Decodable, Hashable, Sendable {
    public let sequence: Int
}

private let dispatchTag = "orchestration.dispatchCommand"

/// Sends a message to a session.
public struct DispatchMessage: RPCCall {
    /// What to do with the message while the agent is still busy. If it is not, all of them start a run.
    public enum Delivery: Hashable, Sendable {
        /// Lets the server choose what the agent supports: steer if it can, else queue.
        case automatic
        /// Runs it on its own after the current run.
        case queue
        /// Adds the message to the current run.
        case steer
        /// Stops the current run and starts over with the message.
        case restart
    }

    private struct Mode: Encodable {
        let type: String
    }

    public typealias Response = DispatchResult
    public static let tag = dispatchTag

    private let type = "message.dispatch"
    private let createdBy = "user"
    private let creationSource = "mobile"
    private let commandId: CommandId
    private let threadId: ThreadId
    private let messageId: MessageId
    private let text: String
    private let attachments: [Attachment]
    private let modelSelection: ModelSelection?
    private let deliveryIntent: String?
    private let dispatchMode: Mode

    /// - Parameter modelSelection: Switches the session to another model, starting with this message.
    public init(
        commandId: CommandId,
        threadId: ThreadId,
        messageId: MessageId,
        text: String,
        attachments: [Attachment] = [],
        modelSelection: ModelSelection? = nil,
        delivery: Delivery = .automatic
    ) {
        self.commandId = commandId
        self.threadId = threadId
        self.messageId = messageId
        self.text = text
        self.attachments = attachments
        self.modelSelection = modelSelection
        switch delivery {
        case .queue: self.deliveryIntent = nil
        case .automatic: self.deliveryIntent = "auto"
        case .steer: self.deliveryIntent = "steer"
        case .restart: self.deliveryIntent = "restart"
        }
        self.dispatchMode = Mode(type: delivery == .queue ? "queue_after_active" : "start_immediately")
    }
}

/// Stops a run.
public struct InterruptRun: RPCCall {
    public typealias Response = DispatchResult
    public static let tag = dispatchTag

    private let type = "run.interrupt"
    private let commandId: CommandId
    private let threadId: ThreadId
    private let runId: RunId

    public init(commandId: CommandId, threadId: ThreadId, runId: RunId) {
        self.commandId = commandId
        self.threadId = threadId
        self.runId = runId
    }
}

/// Answers a `RuntimeRequest`.
public struct RespondToRequest: RPCCall {
    public enum Answer: Hashable, Sendable {
        case decision(ApprovalDecision)
        /// By question id: the `value` (or else `label`) of the chosen option, or the user's own text. A question with
        /// `multiSelect` takes an array of options.
        case answers([String: JSONValue])
    }

    public typealias Response = DispatchResult
    public static let tag = dispatchTag

    private let type = "runtime-request.respond"
    private let commandId: CommandId
    private let threadId: ThreadId
    private let requestId: RuntimeRequestId
    private let decision: ApprovalDecision?
    private let answers: [String: JSONValue]?

    public init(commandId: CommandId, threadId: ThreadId, requestId: RuntimeRequestId, answer: Answer) {
        self.commandId = commandId
        self.threadId = threadId
        self.requestId = requestId
        switch answer {
        case let .decision(decision): (self.decision, self.answers) = (decision, nil)
        case let .answers(answers): (self.decision, self.answers) = (nil, answers)
        }
    }
}
