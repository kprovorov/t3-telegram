import Foundation
import AgentsProtocol

/// What only this phone knows about a server's sessions. Unlike the rest it cannot be loaded again.
struct LocalState: Codable {
    private(set) var drafts: [String: String] = [:]
    /// In the server's time.
    private(set) var readThrough: [String: Date] = [:]

    func draft(for id: ThreadId) -> String? { self.drafts[id.description] }

    func readThrough(_ id: ThreadId) -> Date? { self.readThrough[id.description] }

    mutating func setDraft(_ text: String?, for id: ThreadId) {
        self.drafts[id.description] = text?.isEmpty == true ? nil : text
    }

    mutating func markRead(_ id: ThreadId, through date: Date) {
        self.readThrough[id.description] = max(date, self.readThrough(id) ?? date)
    }

    mutating func remove(_ id: ThreadId) {
        self.drafts[id.description] = nil
        self.readThrough[id.description] = nil
    }
}
