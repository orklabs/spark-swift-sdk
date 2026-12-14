import Foundation
import Synchronization

/// A first-in, first-out cancellation-aware async mutex: `run` starts its operation only after
/// every earlier caller's operation has finished. If a caller's task is cancelled while waiting
/// to acquire the lock, it exits immediately with `CancellationError` without disturbing the
/// queue or running `operation`.
final class AsyncSerialLock: Sendable {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Swift.Error>
    }

    private struct State {
        var isLocked = false
        var waiters: [Waiter] = []
        var pending: Set<UUID> = []
        var cancelled: Set<UUID> = []
    }

    private let state = Mutex(State())

    func run<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        let acquiredImmediately = state.withLock { state -> Bool in
            guard !state.isLocked else { return false }
            state.isLocked = true
            return true
        }
        if acquiredImmediately {
            return
        }

        let id = UUID()
        state.withLock { _ = $0.pending.insert(id) }
        defer {
            state.withLock { state in
                state.pending.remove(id)
                state.cancelled.remove(id)
            }
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Swift.Error>) in
                enum Action { case acquire, cancel, queued }
                let action: Action = state.withLock { state in
                    if state.cancelled.remove(id) != nil {
                        return .cancel
                    }
                    if !state.isLocked {
                        state.isLocked = true
                        return .acquire
                    }
                    state.waiters.append(Waiter(id: id, continuation: continuation))
                    return .queued
                }
                switch action {
                case .acquire:
                    continuation.resume()
                case .cancel:
                    continuation.resume(throwing: CancellationError())
                case .queued:
                    break
                }
            }
        } onCancel: {
            let cancelledContinuation: CheckedContinuation<Void, any Swift.Error>? = state.withLock { state in
                if let index = state.waiters.firstIndex(where: { $0.id == id }) {
                    return state.waiters.remove(at: index).continuation
                }
                if state.pending.contains(id) {
                    state.cancelled.insert(id)
                }
                return nil
            }
            cancelledContinuation?.resume(throwing: CancellationError())
        }
    }

    private func release() {
        let next: CheckedContinuation<Void, any Swift.Error>? = state.withLock { state in
            guard !state.waiters.isEmpty else {
                state.isLocked = false
                return nil
            }
            return state.waiters.removeFirst().continuation
        }
        next?.resume()
    }
}
