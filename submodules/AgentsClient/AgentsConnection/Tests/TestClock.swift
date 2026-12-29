import Foundation
import XCTest
@testable import AgentsConnection

/// A clock that stands still until the test moves it.
final class TestClock: @unchecked Sendable {
    private struct Sleeper {
        let id: UUID
        let seconds: TimeInterval
        let end: Date
        let continuation: CheckedContinuation<Void, Error>
    }

    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_800_000_000)
    private var sleepers: [Sleeper] = []
    private var chance = 1.0

    var now: Date { self.lock.withLock { self.time } }

    /// How long everything that sleeps now was told to sleep.
    var sleeps: [TimeInterval] { self.lock.withLock { self.sleepers.map(\.seconds) } }

    /// What `random` returns from now on.
    func setChance(_ chance: Double) {
        self.lock.withLock { self.chance = chance }
    }

    var source: TimeSource {
        TimeSource(
            now: { self.now },
            sleep: { try await self.sleep($0) },
            random: { self.lock.withLock { self.chance } }
        )
    }

    /// Moves on, once something sleeps for exactly `seconds`, just far enough to wake it.
    func pass(_ seconds: TimeInterval, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await eventually("a sleep of \(seconds) s, not only \(self.sleeps)", file: file, line: line) { self.sleeps.contains(seconds) }
        let end = self.lock.withLock { self.sleepers.last { $0.seconds == seconds }!.end }
        self.move(to: end)
    }

    /// Moves on, whatever sleeps.
    func advance(_ seconds: TimeInterval) {
        self.move(to: self.now.addingTimeInterval(seconds))
    }

    private func move(to time: Date) {
        let due: [Sleeper] = self.lock.withLock {
            self.time = max(self.time, time)
            defer { self.sleepers.removeAll { $0.end <= self.time } }
            return self.sleepers.filter { $0.end <= self.time }
        }
        for sleeper in due { sleeper.continuation.resume() }
    }

    private func sleep(_ seconds: TimeInterval) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let isCancelled: Bool = self.lock.withLock {
                    if Task.isCancelled { return true }
                    self.sleepers.append(Sleeper(id: id, seconds: seconds, end: self.time.addingTimeInterval(seconds), continuation: continuation))
                    return false
                }
                if isCancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let sleeper: Sleeper? = self.lock.withLock {
                guard let index = self.sleepers.firstIndex(where: { $0.id == id }) else { return nil }
                return self.sleepers.remove(at: index)
            }
            sleeper?.continuation.resume(throwing: CancellationError())
        }
    }
}

struct Missing: Error {}

/// Waits, in real time, for something that other tasks bring about.
func eventually(
    _ what: @autoclosure () -> String,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ condition: () async throws -> Bool
) async throws {
    let deadline = Date().addingTimeInterval(10)
    while try await !condition() {
        guard Date() < deadline else {
            XCTFail("No \(what())", file: file, line: line)
            throw Missing()
        }
        try await Task.sleep(nanoseconds: 1_000_000)
    }
}
