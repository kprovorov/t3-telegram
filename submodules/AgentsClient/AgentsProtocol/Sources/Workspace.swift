import Foundation

// Diffs and branches: `checkpointDiff.ts`, `review.ts` and `git.ts` in T3 Code's contracts.

/// What one or more turns of a session changed. Turns are named by their run's `ordinal`; 0 is before the first one.
public struct GetTurnDiff: RPCCall {
    public typealias Response = ThreadDiff
    public static let tag = "orchestration.getTurnDiff"

    private let threadId: ThreadId
    private let fromTurnCount: Int
    private let toTurnCount: Int
    private let ignoreWhitespace: Bool?

    /// The changes after turn `from`, up to and including turn `to`.
    public init(threadId: ThreadId, from: Int, to: Int, ignoreWhitespace: Bool? = nil) {
        self.threadId = threadId
        self.fromTurnCount = from
        self.toTurnCount = to
        self.ignoreWhitespace = ignoreWhitespace
    }
}

/// What a session changed from its start up to a turn.
public struct GetFullThreadDiff: RPCCall {
    public typealias Response = ThreadDiff
    public static let tag = "orchestration.getFullThreadDiff"

    private let threadId: ThreadId
    private let toTurnCount: Int
    private let ignoreWhitespace: Bool?

    public init(threadId: ThreadId, to: Int, ignoreWhitespace: Bool? = nil) {
        self.threadId = threadId
        self.toTurnCount = to
        self.ignoreWhitespace = ignoreWhitespace
    }
}

public struct ThreadDiff: Decodable, Hashable, Sendable {
    /// The diff of another repository the project works in.
    public struct Repository: Decodable, Hashable, Sendable {
        public let name: String
        public let relativePath: String
        public let diff: String
    }

    public let threadId: ThreadId
    public let fromTurnCount: Int
    public let toTurnCount: Int
    /// A git patch.
    public let diff: String
    public let repositories: [Repository]?

    /// The server cut the patch off and ended it with a note.
    public var isTruncated: Bool { self.diff.hasSuffix("\n\n[truncated]") }
}

/// The changes in a folder: those not committed yet, and those of its branch.
public struct GetDiffPreview: RPCCall {
    public static let tag = "review.getDiffPreview"

    private let cwd: String
    private let baseRef: String?
    private let ignoreWhitespace: Bool?

    public init(cwd: String, baseRef: String? = nil, ignoreWhitespace: Bool? = nil) {
        self.cwd = cwd
        self.baseRef = baseRef
        self.ignoreWhitespace = ignoreWhitespace
    }

    public struct Response: Decodable, Hashable, Sendable {
        public let generatedAt: Date
        public let sources: [Source]
    }

    public struct Source: Decodable, Hashable, Sendable {
        public enum Kind: String, Sendable, CaseIterable {
            case workingTree = "working-tree"
            case branchRange = "branch-range"
            case commit
        }

        public struct File: Decodable, Hashable, Sendable {
            public let path: String
            public let previousPath: String?
            /// Such as `new` or `change`.
            public let changeType: String?
            public let additions: Int
            public let deletions: Int
        }

        public let id: String
        public let kind: Open<Kind>
        public let title: String
        public let baseRef: String?
        public let headRef: String?
        /// A git patch.
        public let diff: String
        /// Stays the same as long as `diff` does.
        public let diffHash: String
        public let truncated: Bool
        public let files: [File]?
    }
}

/// The branches of a repository, a page at a time.
public struct ListRefs: RPCCall {
    public enum Kind: String, Encodable, Sendable {
        case all
        case local
        case remote
    }

    public struct Response: Decodable, Hashable, Sendable {
        public let isRepo: Bool
        public let refs: [Ref]
        /// Pass it as `cursor` for the next page.
        public let nextCursor: Int?
        public let totalCount: Int
    }

    public struct Ref: Decodable, Hashable, Sendable {
        public let name: String
        public let isRemote: Bool?
        public let current: Bool
        public let isDefault: Bool
        /// Where the branch is checked out, if it is.
        public let worktreePath: String?
    }

    public static let tag = "vcs.listRefs"

    private let cwd: String
    private let query: String?
    private let cursor: Int?
    private let refKind: Kind?
    private let limit: Int?

    public init(cwd: String, query: String? = nil, cursor: Int? = nil, kind: Kind? = nil, limit: Int? = nil) {
        self.cwd = cwd
        self.query = query
        self.cursor = cursor
        self.refKind = kind
        self.limit = limit
    }
}
