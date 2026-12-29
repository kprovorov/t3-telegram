import Foundation

/// The clock, and chance. Tests bring their own.
struct TimeSource: Sendable {
    var now: @Sendable () -> Date = { Date() }
    var sleep: @Sendable (_ seconds: TimeInterval) async throws -> Void = { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) }
    /// From 0 to 1.
    var random: @Sendable () -> Double = { Double.random(in: 0...1) }

    struct TimedOut: Error {}

    func withTimeout<Value: Sendable>(_ seconds: TimeInterval, _ work: @escaping @Sendable () async throws -> Value) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
            group.addTask(operation: work)
            group.addTask {
                try await self.sleep(seconds)
                throw TimedOut()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}
