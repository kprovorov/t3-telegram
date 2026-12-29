import Foundation
import AgentsProtocol

/// One session, as far as its stream was followed.
struct SessionState: Codable {
    private(set) var position = StreamPosition()
    private var stored: SessionContent?

    /// Without the rows that do not belong to the conversation now, but may later.
    var content: SessionContent? {
        guard var content = self.stored else { return nil }
        let runs = Dictionary(content.runs.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        content.rows.removeAll { row in
            guard row.visibility.known == .local, let run = row.item.runId.flatMap({ runs[$0] }) else { return false }
            switch run.status.known {
            case .rolledBack:
                return true
            case .queued, .cancelled:
                // A run that had started did get its message, even if it was cancelled later, as when the server restarts.
                if run.status.known == .cancelled, run.startedAt != nil { return false }
                guard case let .userMessage(message) = row.item.content else { return false }
                return message.inputIntent?.known == .queuedTurn
            default:
                return false
            }
        }
        return content
    }

    /// False while there was no snapshot yet.
    var isLoaded: Bool { self.stored != nil }

    var isDeleted: Bool { self.stored?.thread.deletedAt != nil }

    mutating func apply(_ items: [ThreadStreamItem]) -> Applied {
        for item in items { self.apply(item) }
        return self.position.needsSnapshot ? .needsNewSubscription : .upToDate
    }

    private mutating func apply(_ item: ThreadStreamItem) {
        switch item {
        case let .snapshot(snapshot):
            self.position.start(at: snapshot.snapshotSequence, eventLogId: nil)
            self.stored = SessionContent(snapshot.projection)
            return
        case let .synchronized(eventLogId):
            self.position.confirm(eventLogId: eventLogId)
            return
        case .event, .textDelta, .unknown:
            break
        }

        guard !self.position.needsSnapshot, let sequence = item.sequence, self.position.advance(to: sequence) else { return }
        switch item {
        case let .event(_, event):
            self.stored?.apply(event)
        case let .textDelta(delta):
            if self.stored?.apply(delta) == false { self.position.loseTrack() }
        case .snapshot, .synchronized, .unknown:
            break
        }
    }
}

extension SessionContent {
    init(_ projection: ThreadProjection) {
        self.init(
            thread: projection.thread,
            runs: projection.runs,
            messages: projection.messages,
            plans: projection.plans,
            runtimeRequests: projection.runtimeRequests,
            checkpoints: projection.checkpoints,
            rows: projection.visibleTurnItems.map { Row(item: $0.item, visibility: $0.visibility) }
        )
    }

    fileprivate mutating func apply(_ event: ThreadEvent) {
        switch event {
        case let .threadUpdated(thread): self.thread = thread
        case let .runUpdated(run): self.runs.put(run, by: \.id)
        case let .messageUpdated(message): self.messages.put(message, by: \.id)
        case let .turnItemUpdated(item): self.put(item)
        case let .planUpdated(plan): self.plans.put(plan, by: \.id)
        case let .runtimeRequestUpdated(request): self.runtimeRequests.put(request, by: \.id)
        case let .checkpointCaptured(checkpoint): self.checkpoints.put(checkpoint, by: \.id)
        case .unknown: break
        }
    }

    /// The session's own rows are in the order of their `ordinal`. Those of the session it was forked from stay where they are.
    private mutating func put(_ item: TurnItem) {
        let row = Row(item: item, visibility: .known(.local))
        if let index = self.rows.lastIndex(where: { $0.item.id == item.id }) {
            if self.rows[index].visibility == row.visibility, self.rows[index].item.ordinal == item.ordinal {
                self.rows[index] = row
                return
            }
            self.rows.remove(at: index)
        }
        let isLater = { (other: Row) in
            other.visibility == row.visibility
                && (other.item.ordinal, other.item.id.description) > (item.ordinal, item.id.description)
        }
        // Nearly always the new row is the last one.
        var index = self.rows.endIndex
        if self.rows.contains(where: isLater) { index = self.rows.firstIndex(where: isLater) ?? index }
        self.rows.insert(row, at: index)
    }

    /// False if text is missing in between. A message, plan or row that is not there was one this app cannot read, and is
    /// left alone: asking again would bring the same one.
    fileprivate mutating func apply(_ delta: TextDelta) -> Bool {
        switch delta.target {
        case let .message(id):
            if let index = self.messages.lastIndex(where: { $0.id == id }) {
                guard let text = delta.applied(to: self.messages[index].text) else { return false }
                self.messages[index].text = text
                self.messages[index].updatedAt = delta.updatedAt
                if delta.isLast { self.messages[index].streaming = false }
            }
            return self.apply(delta, toRow: delta.mirrorItemId, at: delta.mirrorUpdatedAt)
        case let .plan(id):
            if let index = self.plans.lastIndex(where: { $0.id == id }) {
                guard let text = delta.applied(to: self.plans[index].markdown ?? "") else { return false }
                self.plans[index].markdown = text
            }
            return self.apply(delta, toRow: delta.mirrorItemId, at: delta.mirrorUpdatedAt)
        case let .turnItem(id):
            return self.apply(delta, toRow: id, at: delta.updatedAt)
        case .unknown:
            return true
        }
    }

    private mutating func apply(_ delta: TextDelta, toRow id: TurnItemId?, at date: Date) -> Bool {
        guard let id, let index = self.rows.lastIndex(where: { $0.item.id == id }) else { return true }
        var item = self.rows[index].item
        switch item.content {
        case var .assistantMessage(message):
            guard let text = delta.applied(to: message.text) else { return false }
            message.text = text
            message.streaming = message.streaming && !delta.isLast
            item.content = .assistantMessage(message)
        case let .reasoning(text, streaming):
            guard let text = delta.applied(to: text) else { return false }
            item.content = .reasoning(text: text, streaming: streaming && !delta.isLast)
        case let .proposedPlan(id, markdown, streaming):
            guard let markdown = delta.applied(to: markdown) else { return false }
            item.content = .proposedPlan(id, markdown: markdown, streaming: streaming && !delta.isLast)
        default:
            return true
        }
        item.updatedAt = date
        if delta.isLast {
            item.status = .known(.completed)
            item.completedAt = date
        }
        self.rows[index].item = item
        return true
    }
}

private extension Array {
    mutating func put<Id: Equatable>(_ element: Element, by id: KeyPath<Element, Id>) {
        if let index = self.lastIndex(where: { $0[keyPath: id] == element[keyPath: id] }) {
            self[index] = element
        } else {
            self.append(element)
        }
    }
}
