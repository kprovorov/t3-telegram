import AgentsProtocol

/// How far saved state has followed a stream. It is part of that state, so the two are saved together or not at all.
struct StreamPosition: Codable, Hashable {
    private enum Phase: String, Codable {
        /// Only a snapshot can go on from here.
        case needsSnapshot
        /// The snapshot did not say which event log it counts in. `synchronized` will.
        case unconfirmed
        case resumable
    }

    private var phase = Phase.needsSnapshot
    private var sequence = 0
    private var eventLogId: String?

    /// Where to resume, or nil to start over with a snapshot.
    var cursor: StreamCursor? {
        self.phase == .resumable ? StreamCursor(sequence: self.sequence, eventLogId: self.eventLogId) : nil
    }

    var needsSnapshot: Bool { self.phase == .needsSnapshot }

    /// False also for an unnamed log, about which nothing is known.
    func isIn(eventLog eventLogId: String?) -> Bool {
        eventLogId != nil && eventLogId == self.eventLogId
    }

    /// A snapshot counts even if its sequence is lower: a server restored from a backup starts again further back.
    mutating func start(at sequence: Int, eventLogId: String?) {
        self.sequence = sequence
        self.phase = eventLogId == nil ? .unconfirmed : .resumable
        self.eventLogId = eventLogId ?? self.eventLogId
    }

    /// False for a change that is already in the state. What is replayed and what is live may overlap.
    mutating func advance(to sequence: Int) -> Bool {
        guard sequence > self.sequence else { return false }
        self.sequence = sequence
        return true
    }

    /// The server leaves the id out if it is the one we resumed with, and `throughSequence` if it replayed nothing.
    mutating func confirm(eventLogId: String?, throughSequence: Int? = nil) {
        guard !self.needsSnapshot else { return }
        self.sequence = max(self.sequence, throughSequence ?? self.sequence)
        self.eventLogId = eventLogId ?? self.eventLogId
        self.phase = .resumable
    }

    mutating func loseTrack() {
        self.phase = .needsSnapshot
    }
}
