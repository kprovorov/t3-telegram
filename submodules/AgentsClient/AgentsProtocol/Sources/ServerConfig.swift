import Foundation

// Agents and models: `server.ts` and `model.ts` in T3 Code's contracts.

public typealias ProviderInstanceId = WireId<Provider>

/// Follows the configuration of a server. Starts with a `snapshot`.
public struct SubscribeServerConfig: RPCStream {
    public typealias Item = ServerConfigEvent
    public static let tag = "subscribeServerConfig"

    private let omitKeybindings = true

    public init() {}
}

public enum ServerConfigEvent: Decodable, Hashable, Sendable {
    case snapshot(ServerConfig)
    /// All providers, as they are now.
    case providers([Provider])
    /// Something else changed, such as a setting, or the event could not be read.
    case unknown(type: String)

    private enum CodingKeys: String, CodingKey {
        case type, config, payload
    }

    private struct Statuses: Decodable {
        @Readable var providers: [Provider]
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let type = try container.decode(String.self, forKey: .type)
        if type == "snapshot" {
            self = .snapshot(try container.decode(ServerConfig.self, forKey: .config))
        } else if type == "providerStatuses", let statuses = try? container.decode(Statuses.self, forKey: .payload) {
            self = .providers(statuses.providers)
        } else {
            self = .unknown(type: type)
        }
    }
}

/// The part of a server's configuration the app uses.
public struct ServerConfig: Decodable, Hashable, Sendable {
    public let environment: EnvironmentDescriptor
    @Readable public var providers: [Provider]
}

/// One configured agent, such as Codex or Claude Code with a certain account.
public struct Provider: Decodable, Hashable, Sendable {
    public enum Status: String, Sendable {
        case ready
        case warning
        case error
        case disabled
    }

    public struct Model: Decodable, Hashable, Sendable {
        public struct Capabilities: Decodable, Hashable, Sendable {
            public let optionDescriptors: [ModelOption]?
        }

        /// The `model` of a `ModelSelection`.
        public let slug: String
        public let name: String
        public let shortName: String?
        public let isDefault: Bool?
        public let isLegacy: Bool?
        public let capabilities: Capabilities?
    }

    public let instanceId: ProviderInstanceId
    /// The kind of agent, such as `codex`.
    public let driver: String
    public let displayName: String?
    public let enabled: Bool
    public let installed: Bool
    public let status: Open<Status>
    /// What is wrong, when something is.
    public let message: String?
    /// The modes it can run in. Nil or empty means all of them.
    public let supportedRuntimeModes: [Open<RuntimeMode>]?
    @Readable public var models: [Model]
}

/// A setting of a model, such as how hard it thinks. The choice goes into `ModelSelection.options`.
public struct ModelOption: Decodable, Hashable, Sendable {
    public enum Kind: String, Sendable {
        case select
        case boolean
    }

    public struct Choice: Decodable, Hashable, Sendable {
        public let id: String
        public let label: String
        public let description: String?
        public let isDefault: Bool?
    }

    public let id: String
    public let type: Open<Kind>
    public let label: String
    public let description: String?
    /// Of a `select`.
    public let options: [Choice]?
    /// The id of a choice, or a boolean.
    public let currentValue: JSONValue?
}
