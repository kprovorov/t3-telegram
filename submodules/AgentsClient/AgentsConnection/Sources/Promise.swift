import Foundation

/// A value that comes later, once, for any number of tasks that wait for it. Cancelling a task ends its own wait only.
final class Promise<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<Value, Error>?
    private var waiting: [UUID: CheckedContinuation<Value, Error>] = [:]

    /// Only the first result counts.
    func resolve(_ result: Result<Value, Error>) {
        let waiting: [UUID: CheckedContinuation<Value, Error>] = self.lock.withLock {
            guard self.result == nil else { return [:] }
            self.result = result
            defer { self.waiting = [:] }
            return self.waiting
        }
        for continuation in waiting.values { continuation.resume(with: result) }
    }

    func value() async throws -> Value {
        let id = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let result: Result<Value, Error>? = self.lock.withLock {
                    if let result = self.result { return result }
                    if Task.isCancelled { return .failure(CancellationError()) }
                    self.waiting[id] = continuation
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            self.lock.withLock { self.waiting.removeValue(forKey: id) }?.resume(throwing: CancellationError())
        }
    }
}

extension Promise where Value == Void {
    func resolve() {
        self.resolve(.success(()))
    }
}
