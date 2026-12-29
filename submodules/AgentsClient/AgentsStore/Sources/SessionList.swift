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

    var deleted: [ThreadShell] { self.entries.values.filter { $0.place == .deleted }.map(\.shell) }

    func shell(_ id: ThreadId) -> ThreadShell? { self.entries[id.description]?.shell }

    mutating func remove(_ id: ThreadId) {
        self.entries[id.description] = nil
    }

    func isDeleted(_ id: ThreadId) -> Bool { self.entries[id.description]?.place == .deleted }

    mutating func markDeleted(_ id: ThreadId) {
        self.entries[id.description]?.place = .deleted
    }

    /// False if the position did not come from a snapshot yet, so that a new subscription is needed.
    mutating func apply(_ items: [ShellStreamItem]) -> Bool {
        for item in items { self.apply(item) }
        return !self.position.needsSnapshot
    }

    // MARK: Which sessions still exist

    /// The sessions to ask the server for, and the event log that the answer is about.
    var unclear: (threads: [ThreadId], eventLogId: String)? {
        guard let eventLogId = self.position.cursor?.eventLogId else { return nil }
        let threads = self.entries.values.filter { $0.place == .gone || $0.place == .unaccounted }.map(\.shell.id)
        return threads.isEmpty ? nil : (threads.sorted { $0.description < $1.description }, eventLogId)
    }

    /// Those that a server without them has deleted for certain.
    func deleted(among threads: [ThreadId], missingFrom existing: Set<ThreadId>, in eventLogId: String) -> [ThreadId] {
        // Another log may be the one of a restored server. The next `synchronized` asks again.
        guard self.position.counts(in: eventLogId) else { return [] }
        return threads.filter { id in
            // `kept` too: an answer from before the deletion may come in after the news of it.
            let place = self.entries[id.description]?.place
            return !existing.contains(id) && (place == .gone || place == .kept)
        }
    }

    mutating func keep(_ existing: [ThreadId], in eventLogId: String) {
        guard self.position.counts(in: eventLogId) else { return }
        for id in existing {
            guard let place = self.entries[id.description]?.place, place == .gone || place == .unaccounted else { continue }
            self.entries[id.description]?.place = .kept
        }
    }

    /// What this log had, it must have said it lost. What another one lacks may never have been in it.
    private mutating func leaveAll(isSameLog: Bool) {
        for (id, entry) in self.entries where entry.place != .deleted {
            if !isSameLog {
                self.entries[id]?.place = .unaccounted
            } else if entry.place != .unaccounted {
                self.entries[id]?.place = .gone
            }
        }
    }

    // MARK: Following the stream

    private mutating func apply(_ item: ShellStreamItem) {
        switch item {
        case let .snapshot(snapshot):
            self.leaveAll(isSameLog: self.position.counts(in: snapshot.eventLogId))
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
