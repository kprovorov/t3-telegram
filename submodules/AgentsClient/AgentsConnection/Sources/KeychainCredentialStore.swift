#if canImport(Security)
import AgentsProtocol
import Foundation
import Security

/// Keeps credentials in this device's Keychain. They never sync and are not in a backup that another device can restore,
/// and they can be read while the device is locked, once it has been unlocked after a restart.
public struct KeychainCredentialStore: CredentialStore {
    public struct Failure: Error, Equatable {
        public let status: OSStatus
    }

    private let service: String

    /// Items of different services are apart from each other.
    public init(service: String = "agents-server") {
        self.service = service
    }

    public func credentials(for server: ServerId) throws -> ServerCredentials? {
        var query = self.item(server)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw Failure(status: status) }
        // Waiting does not repair what is damaged; pairing again does.
        return try? ServerCredentials(stored: data)
    }

    public func setCredentials(_ credentials: ServerCredentials?, for server: ServerId) throws {
        let item = self.item(server)
        guard let credentials else {
            let status = SecItemDelete(item as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else { throw Failure(status: status) }
            return
        }
        let content: [String: Any] = [
            kSecValueData as String: try credentials.dataToStore(),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(item as CFDictionary, content as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(item.merging(content) { $1 } as CFDictionary, nil)
        }
        guard status == errSecSuccess else { throw Failure(status: status) }
    }

    private func item(_ server: ServerId) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: self.service,
            kSecAttrAccount as String: server.description,
        ]
    }
}
#endif
