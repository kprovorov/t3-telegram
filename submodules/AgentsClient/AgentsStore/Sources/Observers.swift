import Foundation

/// Those who follow a value. One that falls behind gets the newest value, not all of them.
struct Observers<Value: Sendable> {
    private var continuations: [UUID: AsyncStream<Value>.Continuation] = [:]
    private var last: Value?

    var isEmpty: Bool { self.continuations.isEmpty }

    mutating func add(first value: Value, onEnd: @escaping @Sendable (UUID) -> Void) -> AsyncStream<Value> {
        let id = UUID()
        self.last = value
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            continuation.onTermination = { _ in onEnd(id) }
            continuation.yield(value)
            self.continuations[id] = continuation
        }
    }

    mutating func remove(_ id: UUID) {
        self.continuations[id] = nil
    }

    func send(_ value: Value) {
        for continuation in self.continuations.values { continuation.yield(value) }
    }
}

extension Observers where Value: Equatable {
    /// Most changes, such as a moved cursor, show in no list.
    mutating func sendIfNew(_ value: Value) {
        guard value != self.last else { return }
        self.last = value
        self.send(value)
    }
}
