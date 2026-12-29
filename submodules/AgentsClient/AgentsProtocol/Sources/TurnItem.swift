import Foundation

public typealias TurnItemId = WireId<TurnItem>

/// A turn item at its place in the session.
public struct ProjectedTurnItem: Decodable, Hashable, Sendable {
    public enum Visibility: String, Sendable, CaseIterable {
        case local
        /// From the session this one was forked from.
        case inherited
        case synthetic
    }

    public let position: Int
    public let visibility: Open<Visibility>
    public let item: TurnItem
}

/// One row of a session: a message, a command the agent ran, a question it asks, and so on.
public struct TurnItem: Decodable, Hashable, Sendable {
    public enum Status: String, Sendable, CaseIterable {
        case idle
        case pending
        case running
        case waiting
        case completed
        case failed
        case cancelled
        case interrupted
    }

    public enum Content: Hashable, Sendable {
        case userMessage(UserMessage)
        case assistantMessage(AssistantMessage)
        case reasoning(text: String, streaming: Bool)
        case proposedPlan(PlanId, markdown: String, streaming: Bool)
        case todoList(PlanId, [PlanStep])
        case commandExecution(CommandExecution)
        case fileChange(FileChange)
        case fileSearch(FileSearch)
        case webSearch(WebSearch)
        case dynamicTool(DynamicTool)
        case subagent(Subagent)
        case approvalRequest(ApprovalRequest)
        case userInputRequest(UserInputRequest)
        case checkpoint(CheckpointId, [FileSummary])
        /// The user asked for the run to stop.
        case runInterruptRequest(message: String)
        /// The run did stop.
        case runInterruptResult(message: String)
        case notification(summary: String, detail: String?)
        case systemNotice(message: String, level: String?)
        case error(ProviderFailure)
        case compaction(summary: String?)
        /// A type of a newer server, one the app has no row for yet, or one it could not read.
        case unknown(type: String, item: JSONValue)
    }

    public struct UserMessage: Decodable, Hashable, Sendable {
        public let messageId: MessageId
        public let text: String
        public let attachments: [Attachment]
    }

    public struct AssistantMessage: Decodable, Hashable, Sendable {
        public let messageId: MessageId
        public let text: String
        public let attachments: [Attachment]?
        public let streaming: Bool
    }

    public struct CommandExecution: Decodable, Hashable, Sendable {
        public let input: String
        public let description: String?
        public let output: String?
        /// There is output, which the server left out to keep the message small.
        public let outputOmitted: Bool?
        public let exitCode: Int?
    }

    public struct FileChange: Decodable, Hashable, Sendable {
        public let fileName: String
        /// `create`, `edit`, `delete` or `move`.
        public let operation: String?
        public let additions: Int?
        public let deletions: Int?
        public let diffStr: String?
    }

    public struct FileSearch: Decodable, Hashable, Sendable {
        public struct Result: Decodable, Hashable, Sendable {
            public let fileName: String
            public let line: Int?
            public let preview: String?
        }

        public let pattern: String?
        public let results: [Result]?
    }

    public struct WebSearch: Decodable, Hashable, Sendable {
        public struct Result: Decodable, Hashable, Sendable {
            public let title: String?
            public let url: String?
            public let snippet: String?
        }

        public let patterns: [String]?
        public let results: [Result]?
    }

    public struct DynamicTool: Decodable, Hashable, Sendable {
        public let toolName: String?
        public let input: JSONValue?
        public let output: JSONValue?
        public let outputOmitted: Bool?
    }

    public struct Subagent: Decodable, Hashable, Sendable {
        public let childThreadId: ThreadId?
        public let prompt: String
        public let progress: String?
        public let result: String?
    }

    /// The card of a `RuntimeRequest` that wants a decision.
    public struct ApprovalRequest: Decodable, Hashable, Sendable {
        public struct Option: Decodable, Hashable, Sendable {
            public let decision: Open<ApprovalDecision>
            public let label: String
            public let warning: String?
        }

        public let requestId: RuntimeRequestId
        public let requestKind: Open<RuntimeRequest.Kind>
        /// What it is about, such as the command or the path of the file.
        public let prompt: String?
        public let reason: String?
        /// The decisions on offer, when the agent names them.
        public let options: [Option]?
    }

    /// The card of a `RuntimeRequest` that wants answers.
    public struct UserInputRequest: Decodable, Hashable, Sendable {
        public struct Question: Decodable, Hashable, Sendable {
            public struct Option: Decodable, Hashable, Sendable {
                public let label: String
                public let description: String
                /// What to answer with, if not the label.
                public let value: String?
            }

            public let id: String
            public let header: String
            public let question: String
            public let options: [Option]
            public let multiSelect: Bool?
            public let allowCustomAnswer: Bool?
            public let required: Bool?
        }

        public let requestId: RuntimeRequestId
        public let questions: [Question]
    }

    public struct ProviderFailure: Decodable, Hashable, Sendable {
        /// Such as `usage_limit` or `provider_error`.
        public let `class`: String
        public let message: String
        public let code: String?
        /// When a usage limit ends.
        public let resetAt: Date?
    }

    public let id: TurnItemId
    public let runId: RunId?
    public let ordinal: Int
    public let status: Open<Status>
    public let title: String?
    public let startedAt: Date?
    public let completedAt: Date?
    public let updatedAt: Date
    public let content: Content

    private enum CodingKeys: String, CodingKey {
        case id, runId, ordinal, status, title, startedAt, completedAt, updatedAt, type
        case text, streaming, planId, markdown, steps, checkpointId, files, message, summary, detail, level, failure
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(TurnItemId.self, forKey: .id)
        self.runId = try container.decodeIfPresent(RunId.self, forKey: .runId)
        self.ordinal = try container.decode(Int.self, forKey: .ordinal)
        self.status = try container.decode(Open<Status>.self, forKey: .status)
        self.title = try container.decodeIfPresent(String.self, forKey: .title)
        self.startedAt = try container.decodeIfPresent(Date.self, forKey: .startedAt)
        self.completedAt = try container.decodeIfPresent(Date.self, forKey: .completedAt)
        self.updatedAt = try container.decode(Date.self, forKey: .updatedAt)

        let type = try container.decode(String.self, forKey: .type)
        // An item that cannot be read becomes one unknown row instead of an unreadable session.
        self.content = try (try? Self.content(type, container, decoder)) ?? .unknown(type: type, item: JSONValue(from: decoder))
    }

    private static func content(_ type: String, _ container: KeyedDecodingContainer<CodingKeys>, _ decoder: Decoder) throws -> Content? {
        func field<T: Decodable>(_ key: CodingKeys) throws -> T { try container.decode(T.self, forKey: key) }
        func optional<T: Decodable>(_ key: CodingKeys) throws -> T? { try container.decodeIfPresent(T.self, forKey: key) }

        switch type {
        case "user_message": return .userMessage(try UserMessage(from: decoder))
        case "assistant_message": return .assistantMessage(try AssistantMessage(from: decoder))
        case "reasoning": return .reasoning(text: try field(.text), streaming: try field(.streaming))
        case "proposed_plan": return .proposedPlan(try field(.planId), markdown: try field(.markdown), streaming: try field(.streaming))
        case "todo_list": return .todoList(try field(.planId), try field(.steps))
        case "command_execution": return .commandExecution(try CommandExecution(from: decoder))
        case "file_change": return .fileChange(try FileChange(from: decoder))
        case "file_search": return .fileSearch(try FileSearch(from: decoder))
        case "web_search": return .webSearch(try WebSearch(from: decoder))
        case "dynamic_tool": return .dynamicTool(try DynamicTool(from: decoder))
        case "subagent": return .subagent(try Subagent(from: decoder))
        case "approval_request": return .approvalRequest(try ApprovalRequest(from: decoder))
        case "user_input_request": return .userInputRequest(try UserInputRequest(from: decoder))
        case "checkpoint": return .checkpoint(try field(.checkpointId), try field(.files))
        case "run_interrupt_request": return .runInterruptRequest(message: try field(.message))
        case "run_interrupt_result": return .runInterruptResult(message: try field(.message))
        case "notification": return .notification(summary: try field(.summary), detail: try optional(.detail))
        case "system_notice": return .systemNotice(message: try field(.message), level: try optional(.level))
        case "error": return .error(try field(.failure))
        case "compaction": return .compaction(summary: try optional(.summary))
        default: return nil
        }
    }
}
