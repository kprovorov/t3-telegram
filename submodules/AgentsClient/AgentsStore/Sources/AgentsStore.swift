import Foundation
import AgentsProtocol

/// Keeps what paired T3 Code servers sent about their sessions, so that lists and sessions open at once and stay readable
/// offline, plus the user's drafts and what they have read.
///
/// For each subscription, whoever owns the connection asks for the cursor, subscribes with it, and hands every item to
/// `apply` in order. The state in memory is saved a little later, always together with its cursor: after a crash the app is
/// some items behind, and the server sends those again.
public actor AgentsStore {
    private struct ServerState {
        var server: Server
        var local: LocalState
        var list: SessionList
        var isListSaved = true
        var listSubscription = UUID()
    }

    private struct OpenSession {
        var state: SessionState
        var isSaved = true
        var observers = Observers<SessionContent?>()
    }

    private let files: StoreFiles
    private let saveDelay: TimeInterval
    private var serverStates: [ServerId: ServerState] = [:]
    /// The sessions that someone watches or that are not saved yet. The others are only on disk.
    private var openSessions: [SessionId: OpenSession] = [:]
    private var pendingSave: Task<Void, Never>?

    private var serverObservers = Observers<[Server]>()
    private var sessionObservers = Observers<[SessionSummary]>()
    private var requestObservers = Observers<[PendingRequest]>()

    /// Reads the lists of all servers, so do not call it on the main thread.
    ///
    /// Throws if the files cannot be read yet, as before the first unlock after a restart. Try again later then.
    ///
    /// - Parameters:
    ///   - directory: The store's own folder. It keeps it out of backups.
    ///   - saveDelay: Seconds until something new from a server is saved. Every save writes a whole session.
    public init(directory: URL, saveDelay: TimeInterval = 5) throws {
        self.files = try StoreFiles(root: directory)
        self.saveDelay = saveDelay
        for server in try self.files.loadServers() {
            self.serverStates[server.id] = ServerState(
                server: server,
                local: try self.files.loadLocalState(of: server.id),
                list: try self.files.loadList(of: server.id)
            )
        }
    }

    // MARK: Servers

    /// All servers by name, now and after every change.
    public func servers() -> AsyncStream<[Server]> {
        self.serverObservers.add(first: self.currentServers) { [weak self] id in
            Task { await self?.removeServerObserver(id) }
        }
    }

    /// Adds a server, or changes one that is there.
    public func setServer(_ server: Server) throws {
        try self.files.save(server)
        if self.serverStates[server.id] == nil {
            self.serverStates[server.id] = ServerState(server: server, local: LocalState(), list: SessionList())
        } else {
            self.serverStates[server.id]?.server = server
        }
        self.serverObservers.send(self.currentServers)
    }

    /// Deletes a server with its sessions, drafts and read state. Either it goes as a whole, or this throws and all is still there.
    ///
    /// - Returns: The server, for its credentials: deleting what `credentialReference` names is up to the caller.
    @discardableResult
    public func removeServer(_ id: ServerId) throws -> Server {
        let server = try self.serverState(id).server
        try self.files.remove(id)
        self.serverStates[id] = nil
        for (session, open) in self.openSessions where session.server == id {
            open.observers.send(nil)
            self.openSessions[session] = OpenSession(state: SessionState(), observers: open.observers)
            self.closeIfUnused(session)
        }
        self.serverObservers.send(self.currentServers)
        self.listsChanged()
        return server
    }

    // MARK: From the server

    /// Where to resume the session list of a server. Nil means from the start. Ask right before every new subscription: it also
    /// makes the store drop answers to the questions of the last one.
    public func cursor(of server: ServerId) throws -> StreamCursor? {
        let cursor = try self.serverState(server).list.position.cursor
        self.serverStates[server]?.listSubscription = UUID()
        return cursor
    }

    /// Where to resume a session. Nil means from the start.
    public func cursor(of session: SessionId) throws -> StreamCursor? {
        try self.open(session)
        defer { self.closeIfUnused(session) }
        return self.openSessions[session]?.state.position.cursor
    }

    /// Takes in items of `SubscribeShell`.
    public func apply(_ items: [ShellStreamItem], from server: ServerId) throws -> Applied {
        _ = try self.serverState(server)
        let applied = self.serverStates[server]?.list.apply(items) ?? .upToDate
        self.listNeedsSaving(server)
        self.listsChanged()
        // Asked when the list has caught up, as at every connect, and for each session that leaves it after that.
        let isTimeToAsk = items.contains { item in
            switch item {
            case .synchronized, .threadRemoved: return true
            default: return false
            }
        }
        let state = try self.serverState(server)
        guard applied == .upToDate, isTimeToAsk, !state.list.unclear.isEmpty else { return applied }
        return .needsExistenceCheck(
            ExistenceCheck(server: server, threads: state.list.unclear, subscription: state.listSubscription)
        )
    }

    /// Takes in which sessions the server still has. Those it certainly deleted are deleted here, but for their drafts: with
    /// one, the session's row stays until the user decides.
    ///
    /// Only for an answer. An error, or no connection, says nothing about any session.
    public func apply(_ answer: ThreadTitles, to check: ExistenceCheck) throws {
        guard try self.serverState(check.server).listSubscription == check.subscription else { return }
        let deleted = self.serverStates[check.server]?.list.settle(check.threads, existing: Set(answer.titles.keys)) ?? []
        self.listNeedsSaving(check.server)
        self.listsChanged()
        for thread in deleted {
            try self.remove(SessionId(server: check.server, thread: thread), keepingDraft: true)
        }
    }

    /// Takes in items of `SubscribeThread`.
    public func apply(_ items: [ThreadStreamItem], to session: SessionId) throws -> Applied {
        try self.open(session)
        let applied = self.openSessions[session]?.state.apply(items) ?? .upToDate
        if self.openSessions[session]?.state.isDeleted == true {
            try self.remove(session, keepingDraft: true)
            return .sessionDeleted
        }
        // Late items of a subscription that has ended leave nothing behind.
        guard self.openSessions[session]?.state.isLoaded == true else {
            self.closeIfUnused(session)
            return applied
        }
        self.openSessions[session]?.isSaved = false
        self.scheduleSave()
        if let open = self.openSessions[session], !open.observers.isEmpty { open.observers.send(open.state.content) }
        return applied
    }

    /// Deletes a session here, with its draft and read state. For the user to decide: the store finds out by itself what was
    /// deleted on the server. That a server does not open a session proves nothing, as it says the same of any failure.
    public func removeSession(_ session: SessionId) throws {
        try self.remove(session, keepingDraft: false)
    }

    private func remove(_ session: SessionId, keepingDraft: Bool) throws {
        let hasDraft = try self.serverState(session.server).local.draft(for: session.thread) != nil
        try self.files.removeSession(session)
        if let open = self.openSessions[session] {
            open.observers.send(nil)
            self.openSessions[session] = OpenSession(state: SessionState(), observers: open.observers)
            self.closeIfUnused(session)
        }
        if keepingDraft, hasDraft {
            self.serverStates[session.server]?.list.markDeleted(session.thread)
        } else {
            self.serverStates[session.server]?.list.remove(session.thread)
        }
        self.listNeedsSaving(session.server)
        try self.changeLocalState(of: session.server) { local in
            if !keepingDraft { local.setDraft(nil, for: session.thread) }
            local.removeReadState(of: session.thread)
        }
    }

    // MARK: Queries

    /// The sessions of all servers, the last active one first, now and after every change.
    public func sessions() -> AsyncStream<[SessionSummary]> {
        self.sessionObservers.add(first: self.currentSessions) { [weak self] id in
            Task { await self?.removeSessionObserver(id) }
        }
    }

    /// What agents on all servers wait for, the longest wait first, now and after every change.
    public func pendingRequests() -> AsyncStream<[PendingRequest]> {
        self.requestObservers.add(first: self.currentRequests) { [weak self] id in
            Task { await self?.removeRequestObserver(id) }
        }
    }

    /// One session, now and after every change. Nil if nothing of it is stored, or it was deleted.
    public func content(of session: SessionId) throws -> AsyncStream<SessionContent?> {
        try self.open(session)
        let content = self.openSessions[session]?.state.content
        var observers = self.openSessions[session]?.observers ?? Observers()
        let stream = observers.add(first: content) { [weak self] id in
            Task { await self?.removeObserver(id, of: session) }
        }
        self.openSessions[session]?.observers = observers
        return stream
    }

    // MARK: The user's own

    /// The text the user typed into a session but did not send.
    public func draft(for session: SessionId) throws -> String? {
        try self.serverState(session.server).local.draft(for: session.thread)
    }

    /// Saves at once: a draft exists nowhere else. Nil or empty text removes it, and with it a session that was only kept for it.
    public func setDraft(_ text: String?, for session: SessionId) throws {
        try self.changeLocalState(of: session.server) { $0.setDraft(text, for: session.thread) }
        if try self.draft(for: session) == nil, self.serverStates[session.server]?.list.isDeleted(session.thread) == true {
            self.serverStates[session.server]?.list.remove(session.thread)
            self.listNeedsSaving(session.server)
        }
    }

    /// The user has seen the session as it is stored now.
    public func markRead(_ session: SessionId) throws {
        let listed = try self.serverState(session.server).list.shell(session.thread)?.lastActivityAt
        // An open session is often ahead of the list.
        let runs = self.openSessions[session]?.state.content?.runs ?? []
        // Never the phone's own time. If its clock is ahead, what finishes next would count as read.
        guard let seen = (runs.flatMap { [$0.startedAt, $0.completedAt] } + [listed]).compactMap({ $0 }).max() else { return }
        try self.changeLocalState(of: session.server) { $0.markRead(session.thread, through: seen) }
    }

    // MARK: Saving

    /// Saves now what is not saved yet. Call it when the app goes to the background.
    ///
    /// Something that could not be saved does not keep the rest from being saved, and stays due.
    public func save() throws {
        self.pendingSave?.cancel()
        self.pendingSave = nil

        var failure: Error?
        for (id, state) in self.serverStates where !state.isListSaved {
            do {
                try self.files.save(state.list, of: id)
                self.serverStates[id]?.isListSaved = true
            } catch {
                failure = error
            }
        }
        for (id, open) in self.openSessions where !open.isSaved {
            do {
                try self.files.save(open.state, of: id)
                self.openSessions[id]?.isSaved = true
                self.closeIfUnused(id)
            } catch {
                failure = error
            }
        }
        if let failure { throw failure }
    }

    private func scheduleSave() {
        guard self.pendingSave == nil else { return }
        let delay = UInt64(self.saveDelay * 1_000_000_000)
        self.pendingSave = Task { [weak self] in
            guard (try? await Task.sleep(nanoseconds: delay)) != nil else { return }
            // What fails here is saved along with the next change.
            try? await self?.save()
        }
    }

    // MARK: Private

    private func serverState(_ id: ServerId) throws -> ServerState {
        guard let state = self.serverStates[id] else { throw AgentsStoreError.unknownServer }
        return state
    }

    private func open(_ session: SessionId) throws {
        _ = try self.serverState(session.server)
        guard self.openSessions[session] == nil else { return }
        self.openSessions[session] = OpenSession(state: try self.files.loadSession(session))
    }

    private func closeIfUnused(_ session: SessionId) {
        if let open = self.openSessions[session], open.isSaved, open.observers.isEmpty { self.openSessions[session] = nil }
    }

    private func changeLocalState(of server: ServerId, _ change: (inout LocalState) -> Void) throws {
        var local = try self.serverState(server).local
        change(&local)
        try self.files.save(local, of: server)
        self.serverStates[server]?.local = local
        self.listsChanged()
    }

    private func listNeedsSaving(_ server: ServerId) {
        self.serverStates[server]?.isListSaved = false
        self.scheduleSave()
    }

    private var currentServers: [Server] {
        self.serverStates.values.map(\.server).sorted { ($0.name, $0.id.description) < ($1.name, $1.id.description) }
    }

    private var currentSessions: [SessionSummary] {
        self.serverStates.values.flatMap { state -> [SessionSummary] in
            let projects = Dictionary(state.list.projects.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
            let summary = { (shell: ThreadShell, isGoneFromServer: Bool) in
                SessionSummary(
                    id: SessionId(server: state.server.id, thread: shell.id),
                    shell: shell,
                    project: projects[shell.projectId],
                    draft: state.local.draft(for: shell.id),
                    isUnread: !isGoneFromServer && shell.isUnread(readThrough: state.local.readThrough(shell.id)),
                    isGoneFromServer: isGoneFromServer
                )
            }
            return state.list.listed.filter(\.lineage.isListed).map { summary($0, false) }
                // Without a draft there is nothing left to show, whatever the saved list says.
                + state.list.goneFromServer.map { summary($0, true) }.filter { $0.draft != nil }
        }.sorted {
            $0.lastActivityAt != $1.lastActivityAt
                ? $0.lastActivityAt > $1.lastActivityAt
                : $0.id.thread.description < $1.id.thread.description
        }
    }

    private var currentRequests: [PendingRequest] {
        self.serverStates.values.flatMap { state in
            state.list.listed.compactMap { shell in
                shell.pendingRuntimeRequest.map {
                    PendingRequest(session: SessionId(server: state.server.id, thread: shell.id), title: shell.title, request: $0)
                }
            }
        }.sorted {
            ($0.request.createdAt, $0.request.id.description) < ($1.request.createdAt, $1.request.id.description)
        }
    }

    private func listsChanged() {
        if !self.sessionObservers.isEmpty { self.sessionObservers.sendIfNew(self.currentSessions) }
        if !self.requestObservers.isEmpty { self.requestObservers.sendIfNew(self.currentRequests) }
    }

    private func removeServerObserver(_ id: UUID) { self.serverObservers.remove(id) }

    private func removeSessionObserver(_ id: UUID) { self.sessionObservers.remove(id) }

    private func removeRequestObserver(_ id: UUID) { self.requestObservers.remove(id) }

    private func removeObserver(_ id: UUID, of session: SessionId) {
        self.openSessions[session]?.observers.remove(id)
        self.closeIfUnused(session)
    }
}
