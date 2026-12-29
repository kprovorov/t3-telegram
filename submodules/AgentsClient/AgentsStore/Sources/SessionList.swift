import Foundation
import AgentsProtocol

/// The sessions and projects of one server, as far as its list stream was followed.
struct SessionList: Codable {
    /// What is known of a session. The server takes archived and deleted ones off its list alike, so one that left it has to
    /// be asked for.
    private enum Place: String, Codable {
        case listed
        /// Not on the list, but the server said that it exists.
        case kept
        /// It left the list, and this event log knew it: archived or deleted. If the server has it no more, it was deleted.
        case gone
        /// Missing from the snapshot of another event log. That server may have been restored from a backup and never have
        /// heard of it, so not even its word that there is no such session proves a deletion.
        case unaccounted
        /// It was `unaccounted`, and the server says that there is no such session.
        case missing
        /// Deleted on the server, and here only for its draft.
        case deleted
    }

    private struct Entry: Codable {
        var shell: ThreadShell
        var place: Place
    }

    private(set) var position = StreamPosition()
    private(set) var projects: [Project] = []
    private var entries: [String: Entry] = [:]

    var listed: [ThreadShell] { self.entries.values.filter { $0.place == .listed }.map(\.shell) }

    /// The server has them no more, for whatever reason.
    var goneFromServer: [ThreadShell] {
        self.entries.values.filter { $0.place == .deleted || $0.place == .missing }.map(\.shell)
    }

    func shell(_ id: ThreadId) -> ThreadShell? { self.entries[id.description]?.shell }

    mutating func remove(_ id: ThreadId) {
        self.entries[id.description] = nil
    }

    func isDeleted(_ id: ThreadId) -> Bool { self.entries[id.description]?.place == .deleted }

    mutating func markDeleted(_ id: ThreadId) {
        self.entries[id.description]?.place = .deleted
    }

    mutating func apply(_ items: [ShellStreamItem]) -> Applied {
        for item in items { self.apply(item) }
        return self.position.needsSnapshot ? .needsNewSubscription : .upToDate
    }

    // MARK: Which sessions still exist

    /// The sessions to ask the server for.
    var unclear: [ThreadId] {
        self.entries.values.filter { [.gone, .unaccounted, .missing].contains($0.place) }.map(\.shell.id)
            .sorted { $0.description < $1.description }
    }

    /// Takes in which of these sessions the server has.
    ///
    /// - Returns: Those that it has certainly deleted.
    mutating func settle(_ threads: [ThreadId], existing: Set<ThreadId>) -> [ThreadId] {
        threads.filter { id in
            switch (self.entries[id.description]?.place, existing.contains(id)) {
            case (.gone, true), (.unaccounted, true), (.missing, true):
                self.entries[id.description]?.place = .kept
                return false
            // `kept` too: an answer from before the deletion may come in after the news of it.
            case (.gone, false), (.kept, false):
                return true
            case (.unaccounted, false):
                self.entries[id.description]?.place = .missing
                return false
            default:
                return false
            }
        }
    }

    /// What this log had, it must have said it lost. What another one lacks may never have been in it.
    private mutating func leaveAll(isSameLog: Bool) {
        for (id, entry) in self.entries {
            switch entry.place {
            case .listed, .kept, .gone: self.entries[id]?.place = isSameLog ? .gone : .unaccounted
            case .unaccounted, .missing, .deleted: break
            }
        }
    }

    // MARK: Following the stream

    private mutating func apply(_ item: ShellStreamItem) {
        switch item {
        case let .snapshot(snapshot):
            self.leaveAll(isSameLog: self.position.isIn(eventLog: snapshot.eventLogId))
            self.position.start(at: snapshot.snapshotSequence, eventLogId: snapshot.eventLogId)
            for shell in snapshot.archivedThreads { self.put(shell, isListed: false) }
            for shell in snapshot.threads { self.put(shell, isListed: true) }
            self.projects = snapshot.projects.map(self.keepingIdentity)
            return
        case let .repositoryIdentities(projects):
            for project in projects {
                guard let index = self.projects.firstIndex(where: { $0.id == project.id }) else { continue }
                self.projects[index].repositoryIdentity = project.repositoryIdentity
            }
            return
        case let .synchronized(eventLogId, throughSequence):
            self.position.confirm(eventLogId: eventLogId, throughSequence: throughSequence)
            return
        default:
            break
        }

        guard !self.position.needsSnapshot, let sequence = item.sequence, self.position.advance(to: sequence) else { return }
        switch item {
        case let .projectUpdated(_, project):
            let project = self.keepingIdentity(project)
            if let index = self.projects.firstIndex(where: { $0.id == project.id }) {
                self.projects[index] = project
            } else {
                self.projects.append(project)
            }
        case let .projectRemoved(_, id):
            self.projects.removeAll { $0.id == id }
        case let .threadUpdated(_, location, shell):
            self.put(shell, isListed: location.known == .active)
        case let .threadPatched(_, location, id, patch):
            // The server patches only what it sent before. Without that row, or if the patch does not fit it, the row was one
            // this app cannot read, and asking again would bring the same one.
            guard let shell = self.shell(id), let patched = try? patch.applied(to: shell) else { return }
            self.put(patched, isListed: location.known == .active)
        case let .threadRemoved(_, _, id):
            guard self.entries[id.description]?.place != .deleted else { return }
            self.entries[id.description]?.place = .gone
        case .cursor, .unknown, .snapshot, .repositoryIdentities, .synchronized:
            break
        }
    }

    private mutating func put(_ shell: ThreadShell, isListed: Bool) {
        self.entries[shell.id.description] = Entry(shell: shell, place: isListed ? .listed : .kept)
    }

    /// The server looks identities up after it sent the project, so a project without one may just not have it yet.
    private func keepingIdentity(_ project: Project) -> Project {
        guard project.repositoryIdentity == nil else { return project }
        let known = self.projects.first { $0.id == project.id && $0.workspaceRoot == project.workspaceRoot }
        var project = project
        project.repositoryIdentity = known?.repositoryIdentity
        return project
    }
}
