import Foundation
import AgentsProtocol

/// The sessions and projects of one server, as far as its list stream was followed.
struct SessionList: Codable {
    struct Entry: Codable {
        var shell: ThreadShell
        /// False once the server took it off its list. That happens to an archived session as well as to a deleted one, and
        /// a snapshot may leave out sessions that still exist, so what the user has of the session stays.
        var isListed: Bool
    }

    private(set) var position = StreamPosition()
    private(set) var projects: [Project] = []
    private var entries: [String: Entry] = [:]

    var listed: [ThreadShell] { self.entries.values.filter(\.isListed).map(\.shell) }

    func shell(_ id: ThreadId) -> ThreadShell? { self.entries[id.description]?.shell }

    mutating func remove(_ id: ThreadId) {
        self.entries[id.description] = nil
    }

    mutating func apply(_ items: [ShellStreamItem]) -> Applied {
        for item in items { self.apply(item) }
        return self.position.needsSnapshot ? .needsNewSubscription : .upToDate
    }

    private mutating func apply(_ item: ShellStreamItem) {
        switch item {
        case let .snapshot(snapshot):
            self.position.start(at: snapshot.snapshotSequence, eventLogId: snapshot.eventLogId)
            self.entries = self.entries.mapValues { Entry(shell: $0.shell, isListed: false) }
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
        case let .synchronized(eventLogId):
            self.position.confirm(eventLogId: eventLogId)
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
            self.entries[id.description]?.isListed = false
        case .cursor, .unknown, .snapshot, .repositoryIdentities, .synchronized:
            break
        }
    }

    private mutating func put(_ shell: ThreadShell, isListed: Bool) {
        self.entries[shell.id.description] = Entry(shell: shell, isListed: isListed)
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
