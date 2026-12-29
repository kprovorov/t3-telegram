import Foundation
import AgentsProtocol

/// The store's folder:
///
///     servers/server-<id>/server.json          the `Server`
///                         local.json           drafts and read state, which exist nowhere else
///                         list.json            the session list with its cursor
///                         sessions/<id>.json   a session with its cursor
///     removed/                                 servers on their way out
///
/// Every file is replaced as a whole, so it always holds one consistent state.
struct StoreFiles {
    /// Of `list.json` and `sessions/`. Raise it when a stored type changes, also in `AgentsProtocol`: a resumed stream sends only
    /// changes, so an old file would keep lacking a new field. Files of another version are ignored and loaded anew.
    static let cacheVersion = 2

    private struct Cached<Value: Codable>: Codable {
        let version: Int
        let value: Value
    }

    private let root: URL
    private var servers: URL { self.root.appendingPathComponent("servers", isDirectory: true) }
    private var removed: URL { self.root.appendingPathComponent("removed", isDirectory: true) }

    init(root: URL) throws {
        self.root = root
        try self.createDirectory(self.servers)
        #if canImport(Darwin)
        // Covers everything inside. Nearly all of it can be loaded again, and the drafts are as private as the rest.
        var folder = root
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try folder.setResourceValues(values)
        #endif
        try? FileManager.default.removeItem(at: self.removed)
    }

    // MARK: Servers

    func loadServers() throws -> [Server] {
        try FileManager.default.contentsOfDirectory(at: self.servers, includingPropertiesForKeys: nil).compactMap {
            try self.read(Server.self, from: $0.appendingPathComponent("server.json"))
        }
    }

    func save(_ server: Server) throws {
        try self.createDirectory(self.folder(of: server.id).appendingPathComponent("sessions", isDirectory: true))
        try self.write(server, to: self.folder(of: server.id).appendingPathComponent("server.json"))
    }

    /// Moves the server's folder away in one step, so that a crash cannot leave half of it behind.
    func remove(_ server: ServerId) throws {
        try self.createDirectory(self.removed)
        let grave = self.removed.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.moveItem(at: self.folder(of: server), to: grave)
        // If this fails, the next start does it.
        try? FileManager.default.removeItem(at: grave)
    }

    // MARK: What belongs to a server

    func loadLocalState(of server: ServerId) throws -> LocalState {
        try self.read(LocalState.self, from: self.localState(of: server)) ?? LocalState()
    }

    func save(_ state: LocalState, of server: ServerId) throws {
        try self.write(state, to: self.localState(of: server))
    }

    func loadList(of server: ServerId) throws -> SessionList {
        try self.readCached(SessionList.self, from: self.list(of: server)) ?? SessionList()
    }

    func save(_ list: SessionList, of server: ServerId) throws {
        try self.write(Cached(version: Self.cacheVersion, value: list), to: self.list(of: server))
    }

    func loadSession(_ id: SessionId) throws -> SessionState {
        try self.readCached(SessionState.self, from: self.session(id)) ?? SessionState()
    }

    func save(_ state: SessionState, of id: SessionId) throws {
        try self.write(Cached(version: Self.cacheVersion, value: state), to: self.session(id))
    }

    func removeSession(_ id: SessionId) throws {
        let file = self.session(id)
        if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }

    // MARK: Paths

    private func folder(of server: ServerId) -> URL {
        self.servers.appendingPathComponent("server-" + Self.fileName(server.description), isDirectory: true)
    }

    private func localState(of server: ServerId) -> URL { self.folder(of: server).appendingPathComponent("local.json") }

    private func list(of server: ServerId) -> URL { self.folder(of: server).appendingPathComponent("list.json") }

    private func session(_ id: SessionId) -> URL {
        self.folder(of: id.server).appendingPathComponent("sessions/" + Self.fileName(id.thread.description) + ".json")
    }

    /// Ids come from the server, so nothing in them may mean something in a path. Capitals are escaped too: not every file
    /// system tells them apart.
    private static func fileName(_ id: String) -> String {
        id.utf8.map { byte in
            switch byte {
            case UInt8(ascii: "a")...UInt8(ascii: "z"), UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"):
                return String(UnicodeScalar(byte))
            default:
                return "_" + String(byte, radix: 16)
            }
        }.joined()
    }

    // MARK: Reading and writing

    /// Nil if there is no such file, or none that makes sense. Throws if it cannot be read now, as before the first unlock
    /// after a restart: taking it for empty would soon overwrite it.
    private func read<Value: Decodable>(_ type: Value.Type, from file: URL) throws -> Value? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        let data = try Data(contentsOf: file)
        return try? JSONValue(parsing: data).decode(type)
    }

    private func readCached<Value: Codable>(_: Value.Type, from file: URL) throws -> Value? {
        guard let cached = try self.read(Cached<Value>.self, from: file), cached.version == Self.cacheVersion else { return nil }
        return cached.value
    }

    private func write<Value: Encodable>(_ value: Value, to file: URL) throws {
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        // Not `complete`: a push may have to be handled while the phone is locked.
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try JSONValue.data(encoding: value).write(to: file, options: options)
    }

    private func createDirectory(_ url: URL) throws {
        var attributes: [FileAttributeKey: Any] = [:]
        #if os(iOS)
        attributes[.protectionKey] = FileProtectionType.completeUntilFirstUserAuthentication
        #endif
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: attributes)
    }
}
