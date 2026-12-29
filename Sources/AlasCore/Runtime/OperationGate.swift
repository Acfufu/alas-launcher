import Foundation

/// Single-flight operation lock with absolute deadlines and cancellation.
///
/// Used to serialize bridge start/stop, upstream sync and uv environment sync.
/// A second caller while an operation is in flight fails fast with
/// `.busy(active:)` instead of queueing. The gate is always released when the
/// wrapped body returns, throws, times out or the caller is cancelled.
public actor OperationGate {
    public enum OperationKind: String, Sendable, Equatable, CaseIterable {
        case sync
        case uvSync
        case startBridge
        case stopBridge
    }

    public struct Handle: Sendable, Equatable {
        public let kind: OperationKind
        public let id: UUID
        public let deadline: Date
    }

    public enum GateError: Error, Equatable, Sendable, LocalizedError {
        case busy(active: OperationKind)
        case deadlineExceeded(operation: OperationKind, seconds: TimeInterval)
        case cancelled(operation: OperationKind)

        public var errorDescription: String? {
            switch self {
            case .busy(let active):
                return "Operation gate is busy with \(active.rawValue)"
            case .deadlineExceeded(let operation, let seconds):
                return "Operation \(operation.rawValue) exceeded its \(seconds)s deadline"
            case .cancelled(let operation):
                return "Operation \(operation.rawValue) was cancelled"
            }
        }
    }

    private var active: Handle?
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    /// Try to claim the gate. Throws `.busy` when another live handle exists.
    /// An unreleased handle whose deadline has already passed is reclaimed.
    public func tryBegin(_ kind: OperationKind, timeout: TimeInterval) throws -> Handle {
        let current = now()
        if let active {
            if active.deadline > current {
                throw GateError.busy(active: active.kind)
            }
            self.active = nil
        }
        let handle = Handle(kind: kind, id: UUID(), deadline: current.addingTimeInterval(timeout))
        active = handle
        return handle
    }

    public func end(_ handle: Handle) {
        if active?.id == handle.id {
            active = nil
        }
    }

    public func activeOperation() -> OperationKind? {
        guard let active else { return nil }
        return active.deadline > now() ? active.kind : nil
    }

    public func isExpired(_ handle: Handle) -> Bool {
        now() >= handle.deadline
    }

    public func remainingTime(for handle: Handle) -> TimeInterval {
        max(0, handle.deadline.timeIntervalSince(now()))
    }

    /// Run `body` exclusively. Enforces:
    /// - single in-flight operation (`.busy`),
    /// - absolute deadline (`.deadlineExceeded`, body task cancelled),
    /// - caller cancellation (`.cancelled`, body task cancelled).
    public func run<T: Sendable>(
        _ kind: OperationKind,
        timeout: TimeInterval,
        _ body: @Sendable @escaping () async throws -> T
    ) async throws -> T {
        let handle = try tryBegin(kind, timeout: timeout)
        let box = RaceBox<T>()
        let bodyTask = Task {
            do {
                box.resolve(.success(try await body()))
            } catch {
                box.resolve(.failure(error))
            }
        }
        let deadline = handle.deadline
        let clock = now
        let watchdog = Task.detached {
            let remaining = deadline.timeIntervalSince(clock())
            if remaining > 0 {
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            }
            if !Task.isCancelled {
                box.resolve(.failure(GateError.deadlineExceeded(operation: kind, seconds: timeout)))
                bodyTask.cancel()
            }
        }
        defer {
            bodyTask.cancel()
            watchdog.cancel()
            if active?.id == handle.id {
                active = nil
            }
        }
        return try await withTaskCancellationHandler {
            try await box.wait()
        } onCancel: {
            box.resolve(.failure(GateError.cancelled(operation: kind)))
            bodyTask.cancel()
        }
    }
}

/// Thread-safe single-shot result box for racing an operation against a deadline.
private final class RaceBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?
    private var continuation: CheckedContinuation<T, Error>?

    func resolve(_ outcome: Result<T, Error>) {
        lock.lock()
        if result != nil {
            lock.unlock()
            return
        }
        result = outcome
        let pending = continuation
        continuation = nil
        lock.unlock()
        if let pending {
            pending.resume(with: outcome)
        }
    }

    func wait() async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            lock.lock()
            if let result {
                lock.unlock()
                cont.resume(with: result)
                return
            }
            continuation = cont
            lock.unlock()
        }
    }
}
